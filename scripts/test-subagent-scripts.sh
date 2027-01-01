#!/usr/bin/env bash
# Validate the subagent delegate scripts against stubbed CLIs (no real API calls).
set -euo pipefail

# Per-call test overrides, never inherited from the host running the suite.
unset TEST_XDG_CONFIG_HOME TEST_OPENCODE_CONFIG_DIR TEST_OPENCODE_SESSION_ID TEST_OPENCODE_SUBAGENT_SERVER
# Ambient OpenCode host variables (OPENCODE_SESSION_ID inside OpenChamber, the
# TUI or the web app) and OPENCODE_SUBAGENT_* overrides would silently switch
# the mode under test. Linked tests set them explicitly through run_delegate.
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep -E '^OPENCODE' || true)

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
stub_dir="$(mktemp -d)"
trap 'rm -rf "$stub_dir"' EXIT

fail() {
  echo "FAIL  $1" >&2
  exit 1
}

# jq must be real; the stubs replace only the provider CLIs.
command -v jq >/dev/null || fail "these tests require jq on PATH"

# Sandbox job state and conf under the temp dir; poll fast so tests stay quick.
run_delegate() {
  local script="$1"
  shift
  STUB_DIR="$stub_dir" \
  STUB_SLEEP="${STUB_SLEEP:-0}" \
  STUB_RESUME_HANG="${STUB_RESUME_HANG:-0}" \
  STUB_FRESH_HANG="${STUB_FRESH_HANG:-0}" \
  STUB_NO_FINAL="${STUB_NO_FINAL:-0}" \
  STUB_EXPORT_FAIL="${STUB_EXPORT_FAIL:-0}" \
  STUB_API_FAIL="${STUB_API_FAIL:-0}" \
  STUB_SERVICE_DOWN="${STUB_SERVICE_DOWN:-0}" \
  STUB_STREAM_ERROR="${STUB_STREAM_ERROR:-}" \
  STUB_VERSION="${STUB_VERSION:-2.4.6}" \
  STUB_SILENT_SLEEP="${STUB_SILENT_SLEEP:-0}" \
  STUB_SESSION="${STUB_SESSION:-ses_oc1}" \
  STUB_STEPS="${STUB_STEPS:-1}" \
  STUB_FILES="${STUB_FILES:-- foo.txt}" \
  STUB_FINISH_DRIFT="${STUB_FINISH_DRIFT:-0}" \
  STUB_LATE_FINAL="${STUB_LATE_FINAL:-0}" \
  STUB_STATUS="${STUB_STATUS:-DONE}" \
  STUB_PARENTS="${STUB_PARENTS:-}" \
  STUB_CREATE_FAIL="${STUB_CREATE_FAIL:-0}" \
  STUB_MOVE_FAIL="${STUB_MOVE_FAIL:-0}" \
  STUB_SERVER_VERSION="${STUB_SERVER_VERSION:-}" \
  STUB_LISTEN_PID="${STUB_LISTEN_PID:-}" \
  OPENCODE_SESSION_ID="${TEST_OPENCODE_SESSION_ID:-}" \
  OPENCODE_SUBAGENT_SERVER="${TEST_OPENCODE_SUBAGENT_SERVER-http://stub.host:4096}" \
  XDG_STATE_HOME="$stub_dir/state" \
  XDG_CONFIG_HOME="${TEST_XDG_CONFIG_HOME:-$stub_dir/config}" \
  OPENCODE_CONFIG_DIR="${TEST_OPENCODE_CONFIG_DIR:-}" \
  DELEGATE_POLL_INTERVAL=1 \
  PATH="$stub_dir:$PATH" bash "$script" "$@"
}

job_of() { echo "$1" | sed -n 's/^JOB: //p'; }
jobdir_of() { echo "$stub_dir/state/workflow-skills/subagents/$1"; }
# opencode-subagent is Task-oriented; pre-Task state still uses the older JOB line.
task_of() { echo "$1" | sed -n 's/^TASK: //p'; }
taskdir_of() { echo "$stub_dir/state/workflow-skills/subagents/$1"; }
conf_file="$stub_dir/config/workflow-skills/subagents.conf"

# Launch, then wait to completion; prints the wait output.
launch_and_wait() {
  local script="$1"
  shift
  local out id
  out="$(run_delegate "$script" "$@")"
  id="$(job_of "$out")"
  [ -n "$id" ] || id="$(task_of "$out")"
  run_delegate "$script" --wait "$id" --poll-timeout 30
}

# --- stub: opencode ---------------------------------------------------------
# Mimics OpenCode 2.x: `--version`, `run --standalone --format json` whose
# stream has no step_finish after the closing text, and `session export`, fed
# from a per-session message store the stub run appends to.
cat >"$stub_dir/opencode" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  echo "opencode v${STUB_VERSION:-2.4.6}"
  exit 0
fi
store_of() { printf '%s/sessions/%s.jsonl' "$STUB_DIR" "$(printf '%s' "$1" | tr -c 'A-Za-z0-9_' '_')"; }

# `--server URL` names the server a call goes to. The stub records the command
# and URL in opencode-server.log, drops the pair, and, like the real CLI, warns
# on stderr when that server's version (STUB_SERVER_VERSION) differs.
server="" args=()
while [ $# -gt 0 ]; do
  if [ "$1" = "--server" ]; then server="${2:-}"; shift 2; else args+=("$1"); shift; fi
done
set -- ${args[@]+"${args[@]}"}
mkdir -p "${STUB_DIR}/sessions"
printf '%s %s %s\n' "${1:-}" "${2:-}" "${server:--}" >>"${STUB_DIR}/opencode-server.log"
if [ -n "$server" ] && [ -n "${STUB_SERVER_VERSION:-}" ]; then
  echo "Warning: Server at $server has version $STUB_SERVER_VERSION; this client is ${STUB_VERSION:-2.4.6}. Continuing anyway." >&2
fi

# Linked-session invariant: a session the stub created with a parentID must
# never be touched through --standalone (the parent's wake would die with the
# private server). Every such call is recorded and refused, in every test.
standalone=0
for a in "$@"; do [ "$a" != "--standalone" ] || standalone=1; done
linked_ids="${STUB_DIR}/sessions/linked.txt"
if [ "$standalone" = 1 ] && [ -s "$linked_ids" ]; then
  while IFS= read -r lid; do
    for a in "$@"; do
      case "$a" in
        "$lid"|*"/$lid"|*"=$lid")
          printf '%s\n' "$*" >>"${STUB_DIR}/invariant-violations"
          echo "stub: --standalone used on linked session $lid" >&2
          exit 97 ;;
      esac
    done
  done <"$linked_ids"
fi
mkdir -p "${STUB_DIR}/sessions"
printf '%s %s %s\n' "${1:-}" "$standalone" "$*" >>"${STUB_DIR}/opencode-standalone.log"

if [ "${1:-}" = "session" ] && [ "${2:-}" = "export" ]; then
  shift 2
  [ "${1:-}" != "--standalone" ] || shift
  printf '%s\n' "$1" >>"${STUB_DIR}/opencode-export.args"
  if [ "${STUB_EXPORT_FAIL:-0}" = "1" ]; then
    echo 'stub export failure' >&2
    exit 1
  fi
  store="$(store_of "$1")"
  jq -n --arg id "$1" --slurpfile m "$( [ -f "$store" ] && echo "$store" || echo /dev/null)" \
    '{info: {id: $id}, messages: $m}'
  exit 0
fi

if [ "${1:-}" = "session" ] && [ "${2:-}" = "list" ]; then
  if [ -f "${STUB_DIR}/sessions/index.jsonl" ]; then jq -s 'reverse' "${STUB_DIR}/sessions/index.jsonl"; else echo '[]'; fi
  exit 0
fi

# `api` models the two calls session archiving uses:
#   patch /api/session/<id> --data '{"archived":true|false}'
#   session.list --param parentID=<id>    (operation form; filters for real)
if [ "${1:-}" = "api" ]; then
  shift
  [ "${1:-}" != "--standalone" ] || shift
  printf '%s\n' "$*" >>"${STUB_DIR}/opencode-api.args"
  param() { local p="" a; for a in "$@"; do [ "$p" != "--param" ] || case "$a" in "$PNAME"=*) printf '%s' "${a#*=}" ;; esac; p="$a"; done; }
  data() { local p="" a; for a in "$@"; do [ "$p" != "--data" ] || printf '%s' "$a"; p="$a"; done; }
  index="${STUB_DIR}/sessions/index.jsonl"
  [ -f "$index" ] || : >"$index"
  if [ "${STUB_SERVICE_DOWN:-0}" = "1" ] || [ -f "${STUB_DIR}/service-down" ]; then
    echo 'Error: Unable to connect. Is the computer able to access the url?' >&2
    exit 1
  fi
  case "${1:-}" in
    session.get)
      sid="$(PNAME=sessionID param "$@")"
      if case " ${STUB_PARENTS:-} " in *" $sid "*) true ;; *) false ;; esac; then
        jq -n --arg id "$sid" '{data: {id: $id, location: {directory: "/parent/tree"}}}'
        exit 0
      fi
      if jq -e --arg id "$sid" 'select(.id == $id)' "$index" >/dev/null 2>&1; then
        jq -s --arg id "$sid" '{data: (map(select(.id == $id)) | last)}' "$index"
        exit 0
      fi
      echo '{"name":"SessionNotFoundError"}' >&2
      exit 1 ;;
    session.create)
      payload="$(data "$@")"
      printf '%s\n' "$payload" >>"${STUB_DIR}/opencode-create.jsonl"
      [ "${STUB_CREATE_FAIL:-0}" != "1" ] || { echo 'stub create failure' >&2; exit 1; }
      sid="${STUB_SESSION:-ses_oc1}"
      printf '%s' "$payload" | jq -c --arg id "$sid" \
        '{id: $id, title: .title, parentID: .parentID, archived: false, location: {directory: "/parent/tree"}}' >>"$index"
      [ -z "$(printf '%s' "$payload" | jq -r '.parentID // empty')" ] || printf '%s\n' "$sid" >>"$linked_ids"
      jq -s --arg id "$sid" '{data: (map(select(.id == $id)) | last)}' "$index"
      exit 0 ;;
    session.interrupt)
      # STUB_INTERRUPT: true (default), false (nothing was running), fail.
      case "${STUB_INTERRUPT:-true}" in
        fail) echo 'stub interrupt failure' >&2; exit 1 ;;
        *) jq -n --argjson i "${STUB_INTERRUPT:-true}" '{data: $i}'; exit 0 ;;
      esac ;;
    session.move)
      sid="$(PNAME=sessionID param "$@")"
      [ "${STUB_MOVE_FAIL:-0}" != "1" ] || exit 0
      d="$(data "$@" | jq -r .directory)"
      jq -c --arg id "$sid" --arg d "$d" 'if .id == $id then .location = {directory: $d} else . end' "$index" >"$index.tmp"
      mv "$index.tmp" "$index"
      exit 0 ;;
  esac
  if [ "${STUB_API_FAIL:-0}" = "1" ]; then
    echo 'stub api failure' >&2
    exit 1
  fi
  mkdir -p "${STUB_DIR}/sessions"
  index="${STUB_DIR}/sessions/index.jsonl"
  [ -f "$index" ] || : >"$index"
  if [ "${1:-}" = "patch" ]; then
    sid="${2##*/}"
    sdata=""
    prev=""
    for a in "$@"; do [ "$prev" != "--data" ] || sdata="$a"; prev="$a"; done
    sval="$(printf '%s' "$sdata" | jq -r 'if has("archived") then .archived else true end' 2>/dev/null || true)"
    [ -n "$sval" ] || sval=true
    if jq -e --arg id "$sid" 'select(.id == $id)' "$index" >/dev/null 2>&1; then
      jq -c --arg id "$sid" --argjson archived "$sval" \
        'if .id == $id then .archived = $archived else . end' "$index" >"$index.tmp"
    else
      jq -c -n --arg id "$sid" --argjson archived "$sval" \
        '{id: $id, title: "", parentID: null, archived: $archived}' >"$index.tmp"
      cat "$index" >>"$index.tmp"
    fi
    mv "$index.tmp" "$index"
    exit 0
  fi
  if [ "${1:-}" = "session.list" ]; then
    parent=""
    prev=""
    for a in "$@"; do
      case "$a" in
        parentID=*) [ "$prev" != "--param" ] || parent="${a#parentID=}" ;;
      esac
      prev="$a"
    done
    jq -s --arg p "$parent" '{data: [.[] | select(.parentID == $p)], cursor: {previous: null, next: null}}' "$index"
    exit 0
  fi
  echo "stub api: unsupported operation: $*" >&2
  exit 1
fi

printf '%s\n' "$*" >>"${STUB_DIR}/opencode.args"
printf '%s\n' "$PWD" >>"${STUB_DIR}/opencode.pwd"

# The worker's real contract is the STATUS/FILES_CHANGED/VERIFICATION/CONCERNS
# block; STUB_STATUS picks which semantic outcome this turn reports.
worker_report() {
  printf 'STATUS: %s\n' "${STUB_STATUS:-DONE}"
  printf 'FILES_CHANGED:\n%s\n' "${STUB_FILES:-- foo.txt}"
  printf 'VERIFICATION:\nstub check -> pass\n'
  if [ "${STUB_STATUS:-DONE}" = "BLOCKED" ]; then
    printf 'QUESTION:\nShould the cache be write-through or write-back?\n'
  fi
  printf 'CONCERNS:\n- none\n'
}

session="${STUB_SESSION:-ses_oc1}"
title=""
prev=""
for a in "$@"; do
  [ "$prev" != "--session" ] || session="$a"
  [ "$prev" != "--title" ] || title="$a"
  prev="$a"
done
mkdir -p "${STUB_DIR}/sessions"
[ -z "$title" ] || jq -c -n --arg id "$session" --arg t "$title" '{id: $id, title: $t, parentID: null, archived: false}' >>"${STUB_DIR}/sessions/index.jsonl"
store="$(store_of "$session")"
# a session created by this run starts empty
[[ " $* " == *" --session "* ]] || : >"$store"
turn="$$-$RANDOM"
last_arg="${!#}"
# fixed, old provider timestamps: liveness must come from real activity, not these
msg() {
  jq -c -n --arg id "msg_${turn}_$1" --arg type "$2" --arg finish "${3:-}" --arg text "${4:-}" --arg tool "${5:-}" \
    --argjson cost "${6:-null}" \
    '{id: $id, type: $type, time: {created: 2000, completed: 2000}}
     + (if $type == "user" then {text: $text} else {} end)
     + (if $type == "assistant" then
          {finish: (if $finish == "" then null else $finish end), cost: $cost,
           content: ((if $text == "" then [] else [{type: "text", text: $text}] end)
                     + (if $tool == "" then [] else [{type: "tool", name: $tool, state: {status: "completed"}}] end))}
        else {} end)' >>"$store"
}
event() {
  jq -c -n --arg type "$1" --arg s "$session" --argjson part "$2" '{type: $type, timestamp: 1, sessionID: $s, part: $part}'
}

msg u user "" "$last_arg"
echo "stub banner noise (must stay out of raw.jsonl)" >&2
if [ -n "${STUB_STREAM_ERROR:-}" ]; then
  jq -c -n --arg s "$session" --arg m "$STUB_STREAM_ERROR" '{type: "error", timestamp: 1, sessionID: $s, error: {type: "unknown", message: $m}}'
  exit 1
fi
case "$*" in *touch-artifact*) : >"$PWD/worker-artifact.txt" ;; esac
case "$*" in *touch-two*) : >"$PWD/worker-artifact.txt"; : >"$PWD/other-artifact.txt" ;; esac
# 2.x says nothing on the stream until the model starts answering
sleep "${STUB_SILENT_SLEEP:-0}"
event step_start '{"type":"step-start"}'
if { [ "${STUB_RESUME_HANG:-0}" = "1" ] && [[ " $* " == *" --session "* ]]; } \
  || { [ "${STUB_FRESH_HANG:-0}" = "1" ] && [[ " $* " != *" --session "* ]]; }; then
  msg a assistant stop "$(worker_report)" "" 0.0042
  msg i idle
  sleep 30
  exit 0
fi
sleep "${STUB_SLEEP:-0}"
# A multi-step turn: one tool step per extra step, each with its own
# step_finish and cost; the closing text step has no step_finish.
i=1
while [ "$i" -lt "${STUB_STEPS:-1}" ]; do
  event tool_use '{"type":"tool","tool":"glob","state":{"status":"completed"}}'
  event step_finish '{"type":"step-finish","reason":"tool-calls","cost":0.0042}'
  msg "t$i" assistant tool-calls "" glob 0.0042
  event step_start '{"type":"step-start"}'
  i=$((i + 1))
done
if [ "${STUB_NO_FINAL:-0}" = "1" ]; then
  # the turn stopped after a tool call, with nothing after it
  event tool_use '{"type":"tool","tool":"glob","state":{"status":"completed"}}'
  msg a assistant tool-calls "" glob 0.0042
  exit 0
fi
if [ "${STUB_LATE_FINAL:-0}" = "1" ]; then
  event text '{"type":"text","text":"Still working."}'
  (
    sleep 3
    event step_start '{"type":"step-start"}'
    event text "$(jq -c -n --arg t "$(worker_report)" '{type: "text", text: $t}')"
    msg a assistant stop "$(worker_report)" "" 0.0042
    msg i idle
  ) &
  exit 0
fi
event text "$(jq -c -n --arg t "$(worker_report)" '{type: "text", text: $t}')"
if [ "${STUB_FINISH_DRIFT:-0}" = "1" ]; then
  msg a assistant end_turn "$(worker_report)" "" 0.0042
else
  msg a assistant stop "$(worker_report)" "" 0.0042
fi
msg i idle
exit 0
STUB
chmod +x "$stub_dir/opencode"

# --- stub: ss ----------------------------------------------------------------
# Host discovery lists listening sockets with `ss -ltnpH`; the stub reports one
# loopback listener on port 4242 owned by STUB_LISTEN_PID, and nothing else.
cat >"$stub_dir/ss" <<'STUB'
#!/usr/bin/env bash
[ -z "${STUB_LISTEN_PID:-}" ] \
  || echo "LISTEN 0 511 127.0.0.1:4242 0.0.0.0:* users:((\"opencode\",pid=$STUB_LISTEN_PID,fd=30))"
STUB
chmod +x "$stub_dir/ss"

oc="$repo_root/skills/opencode-subagent/scripts/delegate.sh"
oc_agent="$stub_dir/config/opencode/agent/workflow-worker.md"

# Ambient config paths must not leak into fixtures. Only explicit TEST_*
# overrides may point a test at another sandbox directory.
ambient_config="$stub_dir/ambient-config"
mkdir -p "$ambient_config/workflow-skills"
printf '%s\n' 'OPENCODE_SUBAGENT_MODEL=ambient/model' >"$ambient_config/workflow-skills/subagents.conf"
out="$(XDG_CONFIG_HOME="$ambient_config" OPENCODE_CONFIG_DIR="$stub_dir/ambient-opencode" \
  run_delegate "$oc" policy --json)"
echo "$out" | jq -e --arg conf "$conf_file" '.conf_file == $conf and .worker_model == null' >/dev/null \
  || fail "opencode: ambient config leaked into test fixtures: $out"

# --- invocation through a symlink -------------------------------------------

# the script is reached as ~/.local/bin/opencode-delegate and through symlinked
# skills directories, so it must resolve its own path, not the link's
link_dir="$stub_dir/link-bin"
mkdir -p "$link_dir"
ln -sf "$oc" "$link_dir/opencode-delegate"
out="$(run_delegate "$link_dir/opencode-delegate" policy 2>&1)" \
  || fail "opencode: invocation through a symlink failed: $out"
grep -q <<<"$out" '^DELEGATION_POLICY:' || fail "opencode: symlinked invocation lost its skill dir: $out"

# the usage block must not silently truncate as the header grows
out="$(run_delegate "$oc" --help)"
grep -q <<<"$out" 'Legacy forms still accepted' || fail "opencode: --help truncates the header: $out"

# --- attempt cost -----------------------------------------------------------

# step_finish carries that step's own cost, not a running total: reporting the
# last one under-reports every multi-step turn
mkdir -p "$(dirname "$conf_file")"
echo 'OPENCODE_SUBAGENT_MODEL=stub/conf-model' >"$conf_file"
out="$(STUB_STEPS=3 run_delegate "$oc" run --json "cost task")"
echo "$out" | jq -e '(.cost_usd * 10000 | round) == 126' >/dev/null \
  || fail "opencode: attempt cost is not the sum of its steps: $(echo "$out" | jq -c '{cost_usd}')"
# close it: later tests resolve a Task by session id, which needs one open owner
run_delegate "$oc" decide "$(echo "$out" | jq -r .task_id)" accept --reason "cost fixture" >/dev/null
rm -f "$conf_file"

# --- removed router ---------------------------------------------------------

# Hooks from an older install still run `route hook`: silent success, or their
# shim denies every native subagent. Nothing under `route` may launch a worker.
tasks_before="$(run_delegate "$oc" list --json)"
out="$(run_delegate "$oc" route hook --host claude <<<'{"hook_event_name":"PreToolUse","tool_name":"Agent"}' 2>&1)" \
  || fail "opencode: route hook must succeed for old hooks: $out"
[ -z "$out" ] || fail "opencode: route hook must stay silent: $out"
for args in "" doctor "record --proposal x"; do
  set +e
  # shellcheck disable=SC2086
  msg="$(run_delegate "$oc" route $args 2>&1)"
  code=$?
  set -e
  [ "$code" -eq 2 ] || fail "opencode: route $args should exit 2, got $code: $msg"
  grep -q "'route' was removed" <<<"$msg" || fail "opencode: route $args does not say it was removed: $msg"
done
[ "$(run_delegate "$oc" list --json)" = "$tasks_before" ] || fail "opencode: a route command created a Task"

# --- delegation policy ------------------------------------------------------

# an unconfigured conf is conservative, not permissive
out="$(run_delegate "$oc" policy)"
grep -q <<<"$out" '^DELEGATION_POLICY: explicit$' || fail "opencode: default policy is not explicit: $out"
grep -q <<<"$out" '^WORKER_MODEL: none$' || fail "opencode: unset worker model not reported: $out"

# retention is configurable and surfaced, not a hard-coded 7-day wipe
grep -q <<<"$out" '^RETENTION_DAYS: 90$' || fail "opencode: default retention not reported: $out"
grep -q <<<"$out" '^RAW_RETENTION_DAYS: 7$' || fail "opencode: raw retention not reported: $out"
run_delegate "$oc" policy --json | jq -e '.retention_days == 90 and .raw_retention_days == 7' >/dev/null \
  || fail "opencode: retention missing from policy --json"

# the policy is settable and readable as JSON
run_delegate "$oc" policy auto >/dev/null
run_delegate "$oc" policy --json | jq -e '.delegation_policy == "auto"' >/dev/null \
  || fail "opencode: policy auto not persisted"

# policy=off refuses to launch at all
run_delegate "$oc" policy off >/dev/null
set +e
msg="$(run_delegate "$oc" --model x/y "task" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: policy off should exit 2, got $code"
grep -q <<<"$msg" 'OpenCode is disabled' || fail "opencode: policy off lacks actionable error: $msg"

# an invalid policy is a config error, not a silent default
echo 'OPENCODE_SUBAGENT_DELEGATION_POLICY=sometimes' >"$conf_file"
set +e
run_delegate "$oc" --model x/y "task" >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: invalid policy should exit 2, got $code"

# policy=explicit permits launching
run_delegate "$oc" policy explicit >/dev/null

# --- worker model resolution ------------------------------------------------

# with no --model and no configured worker model the launch fails loudly:
# inheriting OpenCode's global default would defeat the point of the skill
set +e
msg="$(run_delegate "$oc" "task" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: missing worker model should exit 2, got $code"
grep -q <<<"$msg" 'no worker model' || fail "opencode: missing-model error unclear: $msg"

# from here on a worker model is configured, so launches need not name one
mkdir -p "$(dirname "$conf_file")"
echo 'OPENCODE_SUBAGENT_MODEL=stub/conf-model' >"$conf_file"

# retention never removes unresolved Tasks or unrelated legacy job state
ret_active="$(taskdir_of task_retention_active)"
ret_done="$(taskdir_of task_retention_done)"
ret_sibling="$(jobdir_of legacy-retention-sibling)"
mkdir -p "$ret_active/attempts/attempt_001" "$ret_done/attempts/attempt_001" "$ret_sibling"
printf '{"state":"running"}\n' >"$ret_active/task.json"
printf '{"state":"accepted"}\n' >"$ret_done/task.json"
: >"$ret_active/attempts/attempt_001/raw.jsonl"
: >"$ret_done/attempts/attempt_001/raw.jsonl"
: >"$ret_sibling/status"
touch -d '3 days ago' "$ret_active/task.json" "$ret_active/attempts/attempt_001/raw.jsonl" \
  "$ret_done/task.json" "$ret_done/attempts/attempt_001/raw.jsonl" "$ret_sibling"
printf 'OPENCODE_SUBAGENT_RETENTION_DAYS=0\nOPENCODE_SUBAGENT_RAW_RETENTION_DAYS=0\n' >>"$conf_file"
ret_out="$(run_delegate "$oc" start "retention trigger")"
ret_task="$(task_of "$ret_out")"
[ -f "$ret_active/task.json" ] && [ -f "$ret_active/attempts/attempt_001/raw.jsonl" ] \
  || fail "opencode: retention pruned unresolved Task evidence"
[ ! -e "$ret_done" ] || fail "opencode: retention did not prune an old terminal Task"
[ -e "$ret_sibling/status" ] || fail "opencode: retention touched unrelated legacy job state"
run_delegate "$oc" wait "$ret_task" --poll-timeout 30 >/dev/null
run_delegate "$oc" decide "$ret_task" accept --reason "retention fixture complete" >/dev/null
rm -rf "$ret_active" "$ret_sibling"
# Restore defaults for the remaining tests.
grep -v '^OPENCODE_SUBAGENT_.*RETENTION_DAYS=' "$conf_file" >"$conf_file.tmp"
mv "$conf_file.tmp" "$conf_file"

# --- Task and Attempt creation ----------------------------------------------

# launch returns immediately and names both the Task and its first Attempt
out="$(run_delegate "$oc" --model anthropic/claude-haiku-4-5 "do the thing")"
grep -q <<<"$out" '^TASK: task_' || fail "opencode: no TASK line: $out"
grep -q <<<"$out" '^JOB: task_' || fail "opencode: legacy JOB alias missing: $out"
grep -q <<<"$out" '^ATTEMPT: attempt_001$' || fail "opencode: no ATTEMPT line: $out"
grep -q <<<"$out" '^WATCH:' || fail "opencode: no WATCH line: $out"
grep -q <<<"$out" '^STATUS:' || fail "opencode: legacy STATUS guidance missing: $out"
grep -q <<<"$out" '^PROGRESS:' || fail "opencode: no PROGRESS line: $out"
grep -q <<<"$out" '^REPORT:' || fail "opencode: no REPORT line: $out"
grep -q <<<"$out" '^PROVIDER_REPORT:' || fail "opencode: legacy PROVIDER_REPORT alias missing: $out"
grep -q <<<"$out" '^RESULT:' || fail "opencode: legacy RESULT alias missing: $out"
task="$(task_of "$out")"
td="$(taskdir_of "$task")"

# the exact request is persisted verbatim, not left only in the OpenCode session
[ -f "$td/attempts/attempt_001/request.md" ] || fail "opencode: attempt request not persisted"
grep -qx 'do the thing' "$td/attempts/attempt_001/request.md" \
  || fail "opencode: persisted request does not match what was sent"

# the Task is created with its own durable state and an append-only history
jq -e '.task_id == "'"$task"'" and .attempt_count == 1 and .current_attempt == "attempt_001"' \
  "$td/task.json" >/dev/null || fail "opencode: task.json wrong: $(cat "$td/task.json")"
jq -e '.opencode_version == "2.4.6"' "$td/attempts/attempt_001/meta.json" >/dev/null \
  || fail "opencode: exact CLI version was not persisted with the attempt"
jq -e '.type == "task_created" and .seq == 1' <(head -1 "$td/events.jsonl") >/dev/null \
  || fail "opencode: first event is not task_created"
jq -e 'select(.type == "attempt_started") | .opencode_version == "2.4.6"' "$td/events.jsonl" >/dev/null \
  || fail "opencode: attempt_started event omitted the exact CLI version"

# the dedicated worker agent is installed where opencode can resolve it
[ -f "$oc_agent" ] || fail "opencode: worker agent not synced to $oc_agent"
grep -q '^name: workflow-worker$' "$oc_agent" || fail "opencode: synced agent is not workflow-worker"

# --- successful worker completion -------------------------------------------

res="$(run_delegate "$oc" --wait "$task" --poll-timeout 30)"
grep -qE 'run --standalone --format json --agent workflow-worker --model anthropic/claude-haiku-4-5 --title workflow-worker task_[0-9-]+/attempt_001 do the thing' "$stub_dir/opencode.args" \
  || fail "opencode: unexpected args: $(cat "$stub_dir/opencode.args")"
grep -q <<<"$res" '^SESSION: ses_oc1$' || fail "opencode: session not extracted: $res"
grep -q <<<"$res" '^COST: 0.0042$' || fail "opencode: cost not extracted: $res"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: exit line missing: $res"
grep -q <<<"$res" -- '--- REPORT ---' || fail "opencode: report marker missing: $res"

# the worker's semantic outcome is promoted into state, not left as prose
grep -q <<<"$res" '^WORKER: done$' || fail "opencode: worker outcome not machine-readable: $res"
grep -q <<<"$res" '^TRANSPORT: finished$' || fail "opencode: transport outcome missing: $res"
grep -q <<<"$res" '^VERIFICATION: not_run$' || fail "opencode: verification dimension missing: $res"
grep -q <<<"$res" '^SUPERVISOR: pending$' || fail "opencode: supervisor dimension missing: $res"
jq -e '.worker == "done" and .worker_files_changed == ["foo.txt"]' \
  "$td/attempts/attempt_001/result.json" >/dev/null \
  || fail "opencode: worker report not parsed into result.json"
grep -q '"type":"worker_done"' "$td/events.jsonl" || fail "opencode: no worker_done event"
[ -f "$td/attempts/attempt_001/process.json" ] \
  || fail "opencode: process fingerprint was not persisted"
jq -e '.pid > 0 and .boot_id != null and .start_time != null' "$td/attempts/attempt_001/process.json" >/dev/null \
  || fail "opencode: process fingerprint is incomplete"
[ -f "$td/attempts/attempt_001/provider-process.json" ] \
  || fail "opencode: provider process fingerprint was not persisted"

# malformed, missing, or ambiguous STATUS blocks are never promoted to success
printf 'STATUS: DONE later\n' >"$stub_dir/bad-report.txt"
bad="$(STUB_DIR="$stub_dir" bash -c '
  state_root=/dev/null; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  parse_worker_report "'"$stub_dir"'/bad-report.txt"
')"
echo "$bad" | jq -e '.worker == "no_report"' >/dev/null \
  || fail "opencode: malformed STATUS was trusted: $bad"
printf 'STATUS: DONE\nSTATUS: BLOCKED\nQUESTION:\nWhich one?\n' >"$stub_dir/bad-report.txt"
bad="$(STUB_DIR="$stub_dir" bash -c '
  state_root=/dev/null; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  parse_worker_report "'"$stub_dir"'/bad-report.txt"
')"
echo "$bad" | jq -e '.worker == "no_report"' >/dev/null \
  || fail "opencode: multiple STATUS values were trusted: $bad"
printf 'STATUS: DONE\nFILES_CHANGED:\n- old.txt\nSTATUS: DONE\nFILES_CHANGED:\n- final.txt\nVERIFICATION:\npass\nCONCERNS:\n- none\n' >"$stub_dir/bad-report.txt"
bad="$(STUB_DIR="$stub_dir" bash -c '
  state_root=/dev/null; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  parse_worker_report "'"$stub_dir"'/bad-report.txt"
')"
echo "$bad" | jq -e '.worker == "done" and .worker_files_changed == ["final.txt"]' >/dev/null \
  || fail "opencode: repeated identical STATUS blocks did not use the last report: $bad"
printf '```text\nSTATUS: DONE\nFILES_CHANGED:\n- none\nVERIFICATION:\nnot needed\nQUESTION:\n- none\nCONCERNS:\n- none\n```\n' >"$stub_dir/bad-report.txt"
bad="$(STUB_DIR="$stub_dir" bash -c '
  state_root=/dev/null; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  parse_worker_report "'"$stub_dir"'/bad-report.txt"
')"
echo "$bad" | jq -e '.worker == "done" and .worker_files_changed == [] and .worker_concerns == null and .worker_question == null' >/dev/null \
  || fail "opencode: fenced report polluted parsed fields: $bad"

# a DONE worker is not an accepted task
jq -e '.state == "awaiting_supervisor" and .outcome.supervisor == "pending"' "$td/task.json" >/dev/null \
  || fail "opencode: worker DONE wrongly closed the task"
jq -e '.recommended_action == "verify"' "$td/task.json" >/dev/null \
  || fail "opencode: a finished worker should recommend verification"

# stderr is kept out of the JSON stream
ad="$td/attempts/attempt_001"
grep -q 'banner noise' "$ad/stderr.log" || fail "opencode: stderr.log missing stub noise"
jq -s empty "$ad/raw.jsonl" || fail "opencode: raw.jsonl contaminated (not clean JSONL)"
grep -q 'STATUS: DONE' "$ad/worker-report.txt" || fail "opencode: worker report file missing final response"

# --- independent verification -----------------------------------------------

# a failing verification is recorded, fails loudly, and does not touch the worker
set +e
res="$(run_delegate "$oc" verify "$task" --label acceptance -- sh -c 'echo boom; exit 3')"
code=$?
set -e
[ "$code" -eq 1 ] || fail "opencode: failed verification should exit 1, got $code"
grep -q <<<"$res" '^VERIFICATION: ver_001 failed (exit 3)$' || fail "opencode: verification result wrong: $res"
jq -e '.result == "failed" and .exit_code == 3 and .label == "acceptance"' "$td/verifications/ver_001.json" >/dev/null \
  || fail "opencode: verification record wrong: $(cat "$td/verifications/ver_001.json")"
jq -e '.command | test("echo boom")' "$td/verifications/ver_001.json" >/dev/null \
  || fail "opencode: verification command not persisted"
jq -e '.cwd != null and .started_at != null and .ended_at != null' "$td/verifications/ver_001.json" >/dev/null \
  || fail "opencode: verification record missing cwd/timestamps"
grep -q 'boom' "$td/verifications/ver_001.stdout" || fail "opencode: verification stdout not captured"
jq -e '.outcome.verification == "failed" and .failure_class == "verification_failed"' "$td/task.json" >/dev/null \
  || fail "opencode: failed verification not folded into the task"
grep -q '"type":"verification_failed"' "$td/events.jsonl" || fail "opencode: no verification_failed event"

# --- retry: a new Attempt on the same Task and the same session --------------

# a retry must carry the supervisor's reasoning
set +e
msg="$(run_delegate "$oc" retry "$task" "fix: narrow correction" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: retry without --reason should exit 2, got $code"
grep -q <<<"$msg" 'reason' || fail "opencode: retry error should name --reason: $msg"

: >"$stub_dir/opencode.args"
out="$(STUB_STATUS=BLOCKED run_delegate "$oc" retry "$task" --reason "typecheck still fails in foo.txt" "fix: correct the foo type")"
grep -q <<<"$out" '^ATTEMPT: attempt_002$' || fail "opencode: retry did not create attempt_002: $out"
grep -qx 'fix: correct the foo type' "$td/attempts/attempt_002/request.md" \
  || fail "opencode: correction prompt not persisted verbatim"
jq -e '.retry_of == "attempt_001" and .kind == "retry" and .session_reused == true and .requested_session == "ses_oc1"' \
  "$td/attempts/attempt_002/meta.json" >/dev/null \
  || fail "opencode: attempt_002 not linked to attempt_001: $(cat "$td/attempts/attempt_002/meta.json")"
jq -e '.reason == "typecheck still fails in foo.txt"' "$td/attempts/attempt_002/meta.json" >/dev/null \
  || fail "opencode: retry reason not persisted on the attempt"
grep -q '"decision":"retry"' "$td/events.jsonl" || fail "opencode: retry decision not recorded"

# a new attempt invalidates the previous verification rather than inheriting it
jq -e '.outcome.verification == "not_run"' "$td/task.json" >/dev/null \
  || fail "opencode: stale verification result carried into a new attempt"

STUB_STATUS=BLOCKED run_delegate "$oc" wait "$task" --poll-timeout 30 >/dev/null
grep -q -- '--session ses_oc1 fix: correct the foo type' "$stub_dir/opencode.args" \
  || fail "opencode: retry did not reuse the session: $(cat "$stub_dir/opencode.args")"

# --- BLOCKED is first class --------------------------------------------------

jq -e '.outcome.worker == "blocked" and .outcome.supervisor == "decision_required"' "$td/task.json" >/dev/null \
  || fail "opencode: BLOCKED did not surface as a supervisor decision: $(cat "$td/task.json")"
jq -e '.recommended_action == "supervisor_decision" and .failure_class == "worker_blocked"' "$td/task.json" >/dev/null \
  || fail "opencode: BLOCKED lacks a recovery recommendation"
jq -e '.worker_question | test("write-through")' "$td/attempts/attempt_002/result.json" >/dev/null \
  || fail "opencode: blocked worker's question not extracted: $(cat "$td/attempts/attempt_002/result.json")"
grep -q '"type":"worker_blocked"' "$td/events.jsonl" || fail "opencode: no worker_blocked event"

# the supervisor answers by recording a decision and resuming the same session
run_delegate "$oc" decide "$task" retry --reason "write-through; it must survive a crash" >/dev/null
jq -e '.disposition.decision == "retry" and (.disposition.reason | test("write-through"))' "$td/task.json" >/dev/null \
  || fail "opencode: supervisor decision not durable"

: >"$stub_dir/opencode.args"
out="$(run_delegate "$oc" resume ses_oc1 "Use write-through caching.")"
grep -q <<<"$out" "^TASK: $task$" || fail "opencode: resume by session did not reattach to the task: $out"
grep -q <<<"$out" '^ATTEMPT: attempt_003$' || fail "opencode: resume did not create attempt_003: $out"
run_delegate "$oc" wait "$task" --poll-timeout 30 >/dev/null
grep -q -- '--session ses_oc1 Use write-through caching.' "$stub_dir/opencode.args" \
  || fail "opencode: resume by session id did not reuse it: $(cat "$stub_dir/opencode.args")"

# --- a Session id addresses its Task everywhere ------------------------------

sid_task="$(STUB_SESSION=ses_sid run_delegate "$oc" start --json "session id task" | jq -r .task_id)"
sid_td="$(taskdir_of "$sid_task")"
run_delegate "$oc" wait "$sid_task" --poll-timeout 30 >/dev/null
for op in status wait show attempts events logs; do
  a="$(run_delegate "$oc" "$op" "$sid_task" --json 2>&1)"
  b="$(run_delegate "$oc" "$op" ses_sid --json 2>&1)"
  [ -n "$a" ] && [ "$a" = "$b" ] || fail "opencode: $op by session id differs from by task id: $b"
done
# retry and cancel by Session id act on the owning Task
out="$(STUB_SLEEP=30 run_delegate "$oc" retry ses_sid --reason "session-id retry" "fix: again")"
grep -q <<<"$out" "^TASK: $sid_task$" || fail "opencode: retry by session id hit the wrong task: $out"
set +e; out="$(run_delegate "$oc" cancel ses_sid --keep-task --reason "session id cancel" 2>&1)"; rc=$?; set -e
grep -q "Cancelled by the supervisor" <<<"$out" || fail "opencode: cancel by session id failed: $rc $out"
jq -e '.state != "cancelled"' "$sid_td/task.json" >/dev/null || fail "opencode: cancel --keep-task closed the task"
# a superseded Session resolves to the Task that owned it; none or several is exit 2
sup="$(dirname "$sid_td")/task_zz_superseded"
cp -r "$sid_td" "$sup"
jq '.task_id = "task_zz_superseded" | .session_id = "ses_sup_new"' "$sup/task.json" >"$sup/t" && mv "$sup/t" "$sup/task.json"
find "$sup/attempts" -name result.json -exec sh -c 'jq ".session_id = \"ses_sup_old\"" "$1" >"$1.t" && mv "$1.t" "$1"' _ {} \;
out="$(run_delegate "$oc" status ses_sup_old --json 2>&1 || true)"
jq -e '.task_id == "task_zz_superseded"' <<<"$out" >/dev/null || fail "opencode: superseded session hit the wrong task: $out"
set +e; out="$(run_delegate "$oc" status ses_nobody 2>&1)"; rc=$?; set -e
[ "$rc" -eq 2 ] && grep -q "unknown task or session: ses_nobody" <<<"$out" || fail "opencode: unknown session not exit 2: $rc $out"
jq '.session_id = "ses_sid"' "$sup/task.json" >"$sup/t" && mv "$sup/t" "$sup/task.json"
set +e; out="$(run_delegate "$oc" status ses_sid 2>&1)"; rc=$?; set -e
[ "$rc" -eq 2 ] && grep -q "$sid_task" <<<"$out" && grep -q task_zz_superseded <<<"$out" \
  || fail "opencode: ambiguous session not exit 2 naming both: $rc $out"
rm -rf "$sup"
run_delegate "$oc" verify ses_sid -- true >/dev/null
jq -e '.outcome.verification == "passed"' "$sid_td/task.json" >/dev/null || fail "opencode: verify by session id not recorded"
run_delegate "$oc" decide ses_sid accept --reason "session id form" >/dev/null || true  # exit mirrors the cancelled Attempt
jq -e '.state == "accepted"' "$sid_td/task.json" >/dev/null || fail "opencode: decide by session id did not close the task"

# --- acceptance --------------------------------------------------------------

run_delegate "$oc" verify "$task" -- true >/dev/null
jq -e '.outcome.verification == "passed"' "$td/task.json" >/dev/null || fail "opencode: passing verification not recorded"
run_delegate "$oc" decide "$task" accept --reason "diff matches the spec" >/dev/null
jq -e '.state == "accepted" and .outcome.supervisor == "accepted"' "$td/task.json" >/dev/null \
  || fail "opencode: accept did not close the task"
grep -q '"type":"task_accepted"' "$td/events.jsonl" || fail "opencode: no task_accepted event"

# OPENCODE_CONFIG_DIR wins over XDG for the agent definition, matching OpenCode.
# Run after the main Task is closed so no other delegation is live in the tree.
oc_agent_dir="$stub_dir/oc-agent-dir"
xdg_agent_dir="$stub_dir/xdg-agent-dir"
out="$(STUB_SLEEP=30 STUB_SESSION=ses_agentdir \
  TEST_XDG_CONFIG_HOME="$xdg_agent_dir" TEST_OPENCODE_CONFIG_DIR="$oc_agent_dir" \
  run_delegate "$oc" start --model stub/model "agent config dir")"
agent_task="$(task_of "$out")"
[ -n "$agent_task" ] || fail "opencode: agent config dir start printed no task id: $out"
[ -f "$oc_agent_dir/agent/workflow-worker.md" ] \
  || fail "opencode: worker agent ignored OPENCODE_CONFIG_DIR"
[ ! -e "$xdg_agent_dir/opencode/agent/workflow-worker.md" ] \
  || fail "opencode: worker agent written under XDG despite OPENCODE_CONFIG_DIR"
run_delegate "$oc" cancel "$agent_task" >/dev/null 2>&1 || true

# an accepted task refuses further attempts rather than silently reopening
set +e
run_delegate "$oc" retry "$task" --reason "more" "again" >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: retry of an accepted task should exit 2, got $code"

# --- the whole history is reconstructable from disk alone --------------------

show="$(run_delegate "$oc" show "$task" --json)"
echo "$show" | jq -e '.attempts | length == 3' >/dev/null || fail "opencode: show lost attempts: $show"
echo "$show" | jq -e '[.attempts[].session_id] | unique == ["ses_oc1"]' >/dev/null \
  || fail "opencode: show does not prove session reuse"
echo "$show" | jq -e '.attempts[1].retry_of == "attempt_001" and .attempts[2].retry_of == "attempt_002"' >/dev/null \
  || fail "opencode: attempt chain not reconstructable"
echo "$show" | jq -e '.verifications | length == 2' >/dev/null || fail "opencode: show lost verifications"
echo "$show" | jq -e '[.events[].type] | index("worker_blocked") != null and index("verification_failed") != null
                      and index("supervisor_decision") != null and index("task_accepted") != null' >/dev/null \
  || fail "opencode: event history incomplete"
echo "$show" | jq -e '[.events[].seq] == ([.events[].seq] | sort)' >/dev/null \
  || fail "opencode: event sequence is not monotonic"

run_delegate "$oc" attempts "$task" --json | jq -e 'length == 3' >/dev/null || fail "opencode: attempts --json wrong"
run_delegate "$oc" events "$task" --json | jq -e 'length > 5' >/dev/null || fail "opencode: events --json wrong"
run_delegate "$oc" logs "$task" attempt_002 --stream request | grep -q 'correct the foo type' \
  || fail "opencode: logs cannot recover an old attempt's request"
run_delegate "$oc" logs "$task" --stream report | grep -q 'STATUS: DONE' \
  || fail "opencode: logs default stream wrong"
run_delegate "$oc" list --json | jq -e 'map(select(.task_id == "'"$task"'")) | length == 1' >/dev/null \
  || fail "opencode: list does not show the task"
run_delegate "$oc" list --active --json | jq -e 'map(select(.task_id == "'"$task"'")) | length == 0' >/dev/null \
  || fail "opencode: --active still lists an accepted task"

# --- rejection and takeover --------------------------------------------------

out="$(run_delegate "$oc" run --json "reject me")"
rejected="$(echo "$out" | jq -r .task_id)"
set +e
run_delegate "$oc" decide "$rejected" take_over >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: take_over without --reason should exit 2, got $code"
run_delegate "$oc" decide "$rejected" reject --reason "two failed resumes; doing it myself" >/dev/null
jq -e '.state == "rejected"' "$(taskdir_of "$rejected")/task.json" >/dev/null \
  || fail "opencode: reject did not close the task"
run_delegate "$oc" decide "$rejected" take_over --reason "implementing in-context" >/dev/null
jq -e '.state == "taken_over"' "$(taskdir_of "$rejected")/task.json" >/dev/null \
  || fail "opencode: take_over not recorded"
grep -q '"type":"supervisor_takeover"' "$(taskdir_of "$rejected")/events.jsonl" \
  || fail "opencode: no supervisor_takeover event"

# --- concurrent retry creation and stale-Attempt fencing ---------------------

fence_task="$(run_delegate "$oc" run --json "fencing" | jq -r .task_id)"
fd="$(taskdir_of "$fence_task")"
# Model the exact crash window where attempt_001 wrote result.json but had not
# yet fenced itself, then race its detached finalizer against a real retry.
jq '.authoritative = null' "$fd/attempts/attempt_001/result.json" >"$fd/attempts/attempt_001/result.json.new"
mv "$fd/attempts/attempt_001/result.json.new" "$fd/attempts/attempt_001/result.json"
STUB_DIR="$stub_dir" XDG_STATE_HOME="$stub_dir/state" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"
  agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  while [ "$(json_read "'"$fd"'/task.json" .current_attempt)" != attempt_002 ]; do sleep 0.01; done
  attempt_finalize "'"$fd"'" attempt_001
' >/dev/null &
stale_finalizer=$!
out="$(STUB_SLEEP=4 run_delegate "$oc" retry "$fence_task" --reason "exercise stale fencing" "second attempt")"
grep -q <<<"$out" '^ATTEMPT: attempt_002$' || fail "opencode: concurrent retry did not start attempt_002: $out"
wait "$stale_finalizer"
jq -e '.authoritative == false' "$fd/attempts/attempt_001/result.json" >/dev/null \
  || fail "opencode: a superseded attempt was still treated as authoritative"
jq -e '.current_attempt == "attempt_002" and .state == "running" and .outcome.worker == "pending"' "$fd/task.json" >/dev/null \
  || fail "opencode: a stale attempt overwrote current Task state"
grep -q '"type":"attempt_stale"' "$fd/events.jsonl" || fail "opencode: stale finish not recorded in history"
run_delegate "$oc" wait "$fence_task" --poll-timeout 30 >/dev/null

# Two supervisor retries serialize on the Task lock: exactly one creates the
# next Attempt and the loser observes that it is already running.
set +e
( STUB_SLEEP=4 run_delegate "$oc" retry "$fence_task" --reason "concurrent retry A" "third attempt A" >"$stub_dir/retry-a.out" 2>&1; echo $? >"$stub_dir/retry-a.code" ) &
retry_a=$!
( STUB_SLEEP=4 run_delegate "$oc" retry "$fence_task" --reason "concurrent retry B" "third attempt B" >"$stub_dir/retry-b.out" 2>&1; echo $? >"$stub_dir/retry-b.code" ) &
retry_b=$!
wait "$retry_a"
wait "$retry_b"
set -e
codes="$(sort "$stub_dir/retry-a.code" "$stub_dir/retry-b.code" | tr '\n' ' ')"
[ "$codes" = "0 2 " ] || fail "opencode: concurrent retries did not produce one winner (codes: $codes)
--- retry A: $(cat "$stub_dir/retry-a.out")
--- retry B: $(cat "$stub_dir/retry-b.out")
--- events: $(jq -c '{seq, type, attempt, pid}' "$fd/events.jsonl" | tail -n 20)
--- attempt_003 result: $(cat "$fd/attempts/attempt_003/result.json" 2>/dev/null)"
jq -e '.attempt_count == 3 and .current_attempt == "attempt_003" and .state == "running"' "$fd/task.json" >/dev/null \
  || fail "opencode: concurrent retries corrupted Task state: $(cat "$fd/task.json")"
[ "$(find "$fd/attempts" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 3 ] \
  || fail "opencode: concurrent retries created duplicate/corrupt attempt directories"
run_delegate "$oc" wait "$fence_task" --poll-timeout 30 >/dev/null

# A lock's age cannot evict a live owner. The contender must wait until the
# holder releases even after the lock directory is made artificially old.
rm -f "$stub_dir/lock-ready" "$stub_dir/lock-acquired"
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  trap "exit 143" TERM
  lock_acquire "'"$fd"'"
  touch -d "2 minutes ago" "'"$fd"'/.lock"
  : >"'"$stub_dir"'/lock-ready"
  sleep 3
  lock_release
' &
lock_holder=$!
for _ in {1..300}; do [ -f "$stub_dir/lock-ready" ] && break; sleep 0.1; done
[ -f "$stub_dir/lock-ready" ] || fail "opencode: lock holder did not start"
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  lock_acquire "'"$fd"'"
  : >"'"$stub_dir"'/lock-acquired"
  lock_release
' &
lock_contender=$!
sleep 1
[ ! -f "$stub_dir/lock-acquired" ] || fail "opencode: an old but live Task lock was broken"
wait "$lock_holder"
wait "$lock_contender"
[ -f "$stub_dir/lock-acquired" ] || fail "opencode: contender never acquired the released lock"

# Signal cleanup releases a held lock; a reboot/PID-reuse fingerprint mismatch
# makes an otherwise-live numeric PID stale.
rm -f "$stub_dir/signal-lock-ready"
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  trap "exit 143" TERM
  lock_acquire "'"$fd"'"
  : >"'"$stub_dir"'/signal-lock-ready"
  sleep 30
' &
signal_holder=$!
for _ in {1..300}; do [ -f "$stub_dir/signal-lock-ready" ] && break; sleep 0.1; done
kill -TERM "$signal_holder"
set +e
wait "$signal_holder"
set -e
[ ! -d "$fd/.lock" ] || fail "opencode: Task lock survived owner signal exit"
mkdir "$fd/.lock"
printf '%s\n' "$$" >"$fd/.lock/owner.pid"
printf 'test-stale\n' >"$fd/.lock/owner.token"
jq -n --argjson pid "$$" '{pid:$pid,boot_id:"previous-boot",start_time:"1"}' >"$fd/.lock/process.json"
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  lock_acquire "'"$fd"'"
  lock_release
' || fail "opencode: stale fingerprint lock was not recoverable"

# Reaping a stale lock never breaks a newer live one. Force the interleaving
# that made CI flaky: a contender reads the old owner's PID, the old owner then
# releases and exits, a third process takes the lock, and only then does the
# contender find the old PID dead. It must wait for the new holder, not reap
# its lock. FIFOs sequence the three processes, so no step depends on timing.
race="$stub_dir/lock-race"
mkdir "$race"
mkfifo "$race/to_c" "$race/from_c" "$race/to_n" "$race/from_n"
sleep 300 &
old_owner=$!
mkdir "$fd/.lock"
printf '%s\n' "$old_owner" >"$fd/.lock/owner.pid"
printf 'old-owner-token\n' >"$fd/.lock/owner.token"
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  paused=0 reported=0
  # Pause at the first liveness probe (the old owner), and report the first
  # probe of any other PID, which means the contender is waiting on a holder.
  kill() {
    if [ "$1" = -0 ] && [ "$paused" -eq 0 ]; then
      paused=1; echo paused >"'"$race"'/from_c"; read -r _ <"'"$race"'/to_c"
    elif [ "$1" = -0 ] && [ "$2" != "'"$old_owner"'" ] && [ "$reported" -eq 0 ]; then
      reported=1; echo waiting >"'"$race"'/from_c"
    fi
    builtin kill "$@"
  }
  lock_acquire "'"$fd"'"
  echo acquired >"'"$race"'/from_c"
  lock_release
' &
contender=$!
read -r c_msg <"$race/from_c"
[ "$c_msg" = paused ] || { builtin kill "$contender" "$old_owner" 2>/dev/null; fail "opencode: lock race contender did not probe the old owner ($c_msg)"; }
# The old owner releases and exits; a new holder takes the lock.
rm -rf "$fd/.lock"
kill "$old_owner"
wait "$old_owner" 2>/dev/null || true
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  lock_acquire "'"$fd"'"
  echo held >"'"$race"'/from_n"
  read -r _ <"'"$race"'/to_n"
  if [ "$(cat "'"$fd"'/.lock/owner.token" 2>/dev/null)" = "$lock_token" ]; then s=intact; else s=broken; fi
  echo "$s" >"'"$race"'/from_n"
  lock_release
' &
new_holder=$!
read -r _ <"$race/from_n"
echo go >"$race/to_c"
read -r c_msg <"$race/from_c"
echo go >"$race/to_n"
read -r n_status <"$race/from_n"
if [ "$c_msg" = acquired ]; then
  # The bug: the contender reaped the live lock while the new holder held it.
  wait "$new_holder" "$contender" 2>/dev/null || true
  fail "opencode: a contender reaped a live Task lock after its observed owner exited (holder lock $n_status)"
fi
[ "$c_msg" = waiting ] || fail "opencode: unexpected lock race contender state ($c_msg)"
[ "$n_status" = intact ] || fail "opencode: the live holder lost its lock during the race"
read -r c_msg <"$race/from_c"
wait "$new_holder" || fail "opencode: lock race holder failed"
wait "$contender" || fail "opencode: lock race contender failed"
[ "$c_msg" = acquired ] || fail "opencode: contender never acquired the lock after the live holder released"
[ ! -e "$fd/.lock" ] && [ ! -e "$fd/.lock.reap" ] || fail "opencode: lock race left lock state behind"

# mkdir is not a mutex. uutils mkdir (Ubuntu 26.04's coreutils) exits 0 when
# it races another mkdir of the same path, which let two retries hold the Task
# lock at once in CI. Shim mkdir to always succeed: a contender must still see
# the live holder's lock as busy. FIFOs hold the holder in place, no timing.
mkfifo "$race/held" "$race/release"
STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  lock_acquire "'"$fd"'"
  echo held >"'"$race"'/held"
  read -r _ <"'"$race"'/release"
  lock_release
' &
mkdir_holder=$!
read -r _ <"$race/held"
mkdir_contender="$(STUB_DIR="$stub_dir" bash -c '
  set -euo pipefail
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  mkdir() { command mkdir -p "$@"; }
  if lock_try_acquire "'"$fd"'"; then echo acquired; lock_release; else echo busy; fi
')"
echo go >"$race/release"
wait "$mkdir_holder" || fail "opencode: mkdir-shim lock holder failed"
[ "$mkdir_contender" = busy ] || fail "opencode: a racing mkdir that reports success broke the Task lock ($mkdir_contender)"
[ ! -e "$fd/.lock" ] || fail "opencode: mkdir-shim race left lock state behind"

# Concurrent event writers preserve valid JSONL and a gap-free unique sequence.
for i in {1..12}; do
  STUB_DIR="$stub_dir" bash -c '
    set -euo pipefail
    state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
    . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
    event_append "'"$fd"'" audit_probe "$(jq -cn --arg writer "'"$i"'" "{writer:\$writer}")"
  ' &
done
wait
jq -s -e '([.[].seq] == [range(1; length + 1)]) and ([.[].seq] | unique | length) == length' \
  "$fd/events.jsonl" >/dev/null || fail "opencode: concurrent event append broke JSONL or event sequences: $(jq -c .seq "$fd/events.jsonl" | tr '\n' ' ')"
jq -s -e '[.[] | select(.type == "worker_done" and .attempt == "attempt_003")] | length == 1' \
  "$fd/events.jsonl" >/dev/null || fail "opencode: duplicate terminal event recorded for attempt_003"

# --- liveness, cancellation and recovery -------------------------------------

# a still-running attempt polls out with exit 3 and reports liveness
: >"$stub_dir/opencode.args"
out="$(STUB_SLEEP=6 run_delegate "$oc" "slow task")"
task="$(task_of "$out")"
td="$(taskdir_of "$task")"
set +e
res="$(run_delegate "$oc" --wait "$task" --poll-timeout 1)"
code=$?
set -e
[ "$code" -eq 3 ] || fail "opencode: running wait should exit 3, got $code"
grep -q <<<"$res" '^RUNNING' || fail "opencode: no RUNNING line: $res"
grep -q <<<"$res" 'possibly_stalled=false' || fail "opencode: no liveness in RUNNING line: $res"
# a poll reports progress in one line; the six-line watch block belongs to the
# launch that printed it once, not to every poll
grep -q <<<"$res" '^WATCH:' && fail "opencode: a poll must not reprint the watch block: $res"
grep -q <<<"$res"E '^RUNNING .*returned=' || fail "opencode: RUNNING line lost its return reason: $res"
set +e
res="$(run_delegate "$oc" status "$task" --json)"
set -e
echo "$res" | jq -e '.liveness.process_alive == true and .task_state == "running"' >/dev/null \
  || fail "opencode: liveness missing from status --json: $res"

# the session export feeds provider progress while the fresh run is still going
for _ in $(seq 1 30); do
  if grep -q 'slow task' "$td/attempts/attempt_001/provider-progress.json"; then break; fi
  sleep 1
done
grep -q 'slow task' "$td/attempts/attempt_001/provider-progress.json" \
  || fail "opencode: fresh-run provider progress stayed empty"
[ ! -f "$td/attempts/attempt_001/result.json" ] \
  || fail "opencode: progress check ran after the attempt ended; it proves nothing"

# idle must come from what the provider recorded, not from the snapshot file's
# mtime: the poller rewrites that file on a fixed interval, so its age can never
# exceed the poll interval and possibly_stalled could never fire
adir="$td/attempts/$(jq -r '.current_attempt' "$td/task.json")"
jq -n --argjson t "$(( $(date +%s) * 1000 - 4000 * 1000 ))" '[{time_created: $t, type: "text"}]' \
  >"$adir/provider-progress.json"
touch "$adir/provider-progress.json" "$adir/raw.jsonl"
set +e
res="$(run_delegate "$oc" status "$task" --json)"
set -e
echo "$res" | jq -e '.liveness.last_provider_activity_seconds > 3000' >/dev/null \
  || fail "opencode: provider activity read from file mtime, not recorded rows: $res"

# verification must not run inside the worker's turn
set +e
msg="$(run_delegate "$oc" verify "$task" -- true 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: verify during a running attempt should exit 2, got $code"
grep -q <<<"$msg" "outside the worker's turn" || fail "opencode: verify refusal unclear: $msg"

res="$(run_delegate "$oc" --wait "$task" --poll-timeout 30)"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: slow job did not finish clean: $res"

# `cancel --keep-task` stops the attempt but leaves the Task retryable
out="$(STUB_SLEEP=30 run_delegate "$oc" start "long task")"
task="$(task_of "$out")"
td="$(taskdir_of "$task")"
sleep 2
set +e
res="$(run_delegate "$oc" cancel "$task" --keep-task --reason "stalled")"
code=$?
set -e
[ "$code" -eq 130 ] || fail "opencode: cancel should exit 130, got $code"
grep -q <<<"$res" '^TRANSPORT: cancelled$' || fail "opencode: cancel result unhelpful: $res"
jq -e '.state == "awaiting_supervisor"' "$td/task.json" >/dev/null \
  || fail "opencode: --keep-task should not close the Task"
run_delegate "$oc" retry "$task" --reason "re-run after the stall" "continue" >/dev/null
run_delegate "$oc" wait "$task" --poll-timeout 30 >/dev/null
jq -e '.attempt_count == 2' "$td/task.json" >/dev/null || fail "opencode: retry after cancel did not run"

# a plain `cancel` closes the Task
out="$(STUB_SLEEP=30 run_delegate "$oc" start "cancel me")"
task="$(task_of "$out")"
sleep 2
set +e
run_delegate "$oc" cancel "$task" >/dev/null
code=$?
set -e
[ "$code" -eq 130 ] || fail "opencode: plain cancel should exit 130, got $code"
jq -e '.state == "cancelled"' "$(taskdir_of "$task")/task.json" >/dev/null \
  || fail "opencode: plain cancel did not close the Task"
cancelled_ad="$(taskdir_of "$task")/attempts/attempt_001"
STUB_DIR="$stub_dir" bash -c '
  state_root="'"$stub_dir"'/state/workflow-skills/subagents"; agent_name=workflow-worker
  . "'"$repo_root"'/skills/opencode-subagent/scripts/orchestration.sh"
  ! attempt_alive "'"$cancelled_ad"'"
' || fail "opencode: cancel left the provider process alive"

# A vanished detached supervisor does not make its still-running provider dead.
# Once both processes are gone, recovery records the interrupted Attempt.
out="$(STUB_SLEEP=30 run_delegate "$oc" start "interrupted")"
task="$(task_of "$out")"
td="$(taskdir_of "$task")"
sleep 2
kill -9 "$(cat "$td/attempts/attempt_001/pid")" 2>/dev/null || true
sleep 1
run_delegate "$oc" recover --json | jq -e 'map(select(.task_id == "'"$task"'"))[0].reconciliation == "running"' >/dev/null \
  || fail "opencode: recover ignored a live provider after its supervisor vanished"
provider_pid="$(cat "$td/attempts/attempt_001/provider.pid")"
kill -9 -- "-$provider_pid" 2>/dev/null || kill -9 "$provider_pid" 2>/dev/null || true
sleep 1
run_delegate "$oc" recover --json | jq -e 'map(select(.task_id == "'"$task"'"))[0].reconciliation == "interrupted"' >/dev/null \
  || fail "opencode: recover did not reconcile the interrupted attempt"
jq -e '.state == "awaiting_supervisor" and .failure_class == "interrupted"' "$td/task.json" >/dev/null \
  || fail "opencode: interrupted attempt left the Task inconsistent"
grep -q '"type":"task_reconciled"' "$td/events.jsonl" || fail "opencode: reconciliation not recorded"
before_recover_events="$(wc -l <"$td/events.jsonl")"
before_recover_state="$(sha256sum "$td/task.json" | awk '{print $1}')"
run_delegate "$oc" recover --json >/dev/null
[ "$(wc -l <"$td/events.jsonl")" -eq "$before_recover_events" ] \
  || fail "opencode: repeated recover appended duplicate semantic events"
[ "$(sha256sum "$td/task.json" | awk '{print $1}')" = "$before_recover_state" ] \
  || fail "opencode: repeated recover mutated already-reconciled Task state"

# kill -0 alone is insufficient: a boot/start fingerprint mismatch is treated
# as a dead prior process even when that numeric PID is currently alive.
finger_task="$(run_delegate "$oc" run --json "fingerprint recovery" | jq -r .task_id)"
finger_dir="$(taskdir_of "$finger_task")"
rm -f "$finger_dir/attempts/attempt_001/result.json"
printf '%s\n' "$$" >"$finger_dir/attempts/attempt_001/pid"
jq -n --argjson pid "$$" '{pid:$pid,boot_id:"previous-boot",start_time:"1"}' \
  >"$finger_dir/attempts/attempt_001/process.json"
jq '.state = "running" | .outcome.transport = "running" | .outcome.worker = "pending"' \
  "$finger_dir/task.json" >"$finger_dir/task.json.new"
mv "$finger_dir/task.json.new" "$finger_dir/task.json"
run_delegate "$oc" recover --json | jq -e 'map(select(.task_id == "'"$finger_task"'"))[0].reconciliation == "interrupted"' >/dev/null \
  || fail "opencode: reboot/PID-reuse fingerprint mismatch was treated as live"

# a result written but never folded in is picked up on the next recover
out="$(run_delegate "$oc" run --json "unfolded")"
task="$(echo "$out" | jq -r .task_id)"
td="$(taskdir_of "$task")"
jq '.state = "running" | .outcome.transport = "running" | .outcome.worker = "pending"' "$td/task.json" >"$td/task.json.new"
mv "$td/task.json.new" "$td/task.json"
run_delegate "$oc" recover --json | jq -e 'map(select(.task_id == "'"$task"'"))[0].reconciliation == "finalized"' >/dev/null \
  || fail "opencode: recover did not fold in an orphaned result"
jq -e '.outcome.worker == "done"' "$td/task.json" >/dev/null || fail "opencode: recover lost the worker outcome"

# A command that cannot be executed is auditable and distinct from a command
# that ran and failed its verification assertions.
verify_error_task="$(run_delegate "$oc" run --json "verification infrastructure" | jq -r .task_id)"
verify_error_dir="$(taskdir_of "$verify_error_task")"
set +e
run_delegate "$oc" verify "$verify_error_task" -- command-that-does-not-exist-workflow-skills >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: verification execution error should exit 2, got $code"
jq -e '.result == "error" and .exit_code == 127' "$verify_error_dir/verifications/ver_001.json" >/dev/null \
  || fail "opencode: verification execution error was not recorded distinctly"
jq -e '.outcome.verification == "error" and .failure_class == "verification_error"
       and .recommended_action == "repair_infrastructure"' "$verify_error_dir/task.json" >/dev/null \
  || fail "opencode: verification execution error was folded incorrectly"

# --- preserved transport behaviour -------------------------------------------

# the hard timeout kills the attempt and records it as such
out="$(STUB_SLEEP=30 run_delegate "$oc" --timeout 1 "never finishes")"
task="$(task_of "$out")"
set +e
run_delegate "$oc" --wait "$task" --poll-timeout 30 >/dev/null
code=$?
set -e
[ "$code" -eq 124 ] || fail "opencode: timeout should surface exit 124, got $code"
jq -e '.outcome.transport == "timeout" and .failure_class == "timeout"' "$(taskdir_of "$task")/task.json" >/dev/null \
  || fail "opencode: status not marked timeout"

# conf default applies when the user names no model
: >"$stub_dir/opencode.args"
launch_and_wait "$oc" "conf task" >/dev/null
grep -q -- '--model stub/conf-model' "$stub_dir/opencode.args" \
  || fail "opencode: conf default not applied: $(cat "$stub_dir/opencode.args")"

# explicit --model beats the conf
: >"$stub_dir/opencode.args"
launch_and_wait "$oc" --model explicit/model "task" >/dev/null
grep -q -- '--model explicit/model' "$stub_dir/opencode.args" \
  || fail "opencode: explicit model not passed: $(cat "$stub_dir/opencode.args")"

# --save-default writes the conf (idempotently: one line per key)
launch_and_wait "$oc" --model saved/model --save-default "task" >/dev/null
launch_and_wait "$oc" --model saved/model --save-default "task" >/dev/null
count="$(grep -c '^OPENCODE_SUBAGENT_MODEL=' "$conf_file")"
[ "$count" -eq 1 ] || fail "opencode: conf key duplicated (count=$count)"
grep -q '^OPENCODE_SUBAGENT_MODEL=saved/model$' "$conf_file" || fail "opencode: --save-default not written"

# with no model anywhere the CLI is never reached: no silent fall back to
# whatever model opencode happens to be configured with globally
rm -f "$conf_file"
: >"$stub_dir/opencode.args"
set +e
run_delegate "$oc" "plain task" >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: unconfigured launch should exit 2, got $code"
[ ! -s "$stub_dir/opencode.args" ] || fail "opencode: invoked the CLI without a resolved worker model"
echo 'OPENCODE_SUBAGENT_MODEL=stub/conf-model' >"$conf_file"

# the --resume flag still adopts a session on a fresh launch
: >"$stub_dir/opencode.args"
launch_and_wait "$oc" --resume ses_legacy "fix: rename foo" >/dev/null
grep -q -- '--session ses_legacy fix: rename foo' "$stub_dir/opencode.args" \
  || fail "opencode: --resume did not pass --session: $(cat "$stub_dir/opencode.args")"

# a provider-final response completes a resume even when the CLI event stream hangs
: >"$stub_dir/opencode.args"
out="$(STUB_RESUME_HANG=1 run_delegate "$oc" --resume ses_hang "fix: hung stream")"
task="$(task_of "$out")"
res="$(run_delegate "$oc" --wait "$task" --poll-timeout 30)"
grep -q <<<"$res" '^SESSION: ses_hang$' || fail "opencode: recovered resume session missing: $res"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: provider-complete resume did not finish cleanly: $res"
grep -q 'STATUS: DONE' "$(taskdir_of "$task")/attempts/attempt_001/worker-report.txt" \
  || fail "opencode: recovered resume provider report missing"

# the same provider-final detection protects a fresh run with a hung event stream
out="$(STUB_FRESH_HANG=1 run_delegate "$oc" "hung fresh stream")"
task="$(task_of "$out")"
res="$(run_delegate "$oc" --wait "$task" --poll-timeout 10)"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: provider-complete fresh run did not finish cleanly: $res"

# exit 0 without a provider-final response is incomplete, not successful
out="$(STUB_NO_FINAL=1 run_delegate "$oc" "incomplete task")"
task="$(task_of "$out")"
set +e
res="$(STUB_NO_FINAL=1 run_delegate "$oc" --wait "$task" --poll-timeout 30)"
code=$?
set -e
[ "$code" -eq 4 ] || fail "opencode: incomplete provider turn should exit 4, got $code"
jq -e '.outcome.transport == "incomplete" and .outcome.worker == "no_report"' \
  "$(taskdir_of "$task")/task.json" >/dev/null || fail "opencode: incomplete turn misclassified"
jq -e '.failure_class == "provider_turn_incomplete" and .recommended_action == "resume_same_session"' \
  "$(taskdir_of "$task")/task.json" >/dev/null || fail "opencode: incomplete turn lacks recovery guidance"
grep -q <<<"$res" 'before producing a provider-final response' \
  || fail "opencode: incomplete turn lacks actionable report: $res"

# session export failures fall back to CLI output and still finalize job state
out="$(STUB_EXPORT_FAIL=1 run_delegate "$oc" "export fallback")"
task="$(task_of "$out")"
res="$(run_delegate "$oc" --wait "$task" --poll-timeout 30)"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: export failure replaced successful CLI exit: $res"
# the report survived and was parsed: its status became the worker outcome and
# its VERIFICATION text is rendered
grep -q <<<"$res" '^WORKER: done$' || fail "opencode: export failure lost the CLI report's status: $res"
grep -q <<<"$res" 'stub check -> pass' || fail "opencode: export failure lost the CLI report body: $res"
jq -e '.outcome.transport == "finished"' "$(taskdir_of "$task")/task.json" >/dev/null \
  || fail "opencode: export failure stranded running status"

# A real 2.x client may exit before its final JSONL write reaches the file.
# The old runner stored earlier progress text as no_report while the final
# STATUS block arrived after the runner had finalized.
out="$(STUB_LATE_FINAL=1 STUB_EXPORT_FAIL=1 run_delegate "$oc" run --json "late final stream")"
echo "$out" | jq -e '.outcome.worker == "done" and (.report | contains("STATUS: DONE"))' >/dev/null \
  || fail "opencode: a late final stream write was recorded as no_report: $out"

# Export can remain empty during a live turn. Stream events still carry useful
# tool activity and timestamps for the progress file and stall calculation.
out="$(STUB_EXPORT_FAIL=1 STUB_SLEEP=4 run_delegate "$oc" start "stream progress fallback")"
task="$(task_of "$out")"
for _ in $(seq 1 30); do
  if jq -e 'length > 0' "$(taskdir_of "$task")/attempts/attempt_001/provider-progress.json" >/dev/null 2>&1; then break; fi
  sleep 1
done
jq -e 'length > 0 and .[0].time_created != null' "$(taskdir_of "$task")/attempts/attempt_001/provider-progress.json" >/dev/null \
  || fail "opencode: live stream activity was absent from provider-progress.json"
STUB_EXPORT_FAIL=1 run_delegate "$oc" wait "$task" --poll-timeout 30 >/dev/null

# an unknown provider finish value is schema drift, not proof of incompleteness
out="$(STUB_FINISH_DRIFT=1 run_delegate "$oc" "finish drift")"
task="$(task_of "$out")"
res="$(run_delegate "$oc" --wait "$task" --poll-timeout 30)"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: finish-state drift caused false exit 4: $res"

# session ids reach the CLI as one argument, never interpolated into a query
: >"$stub_dir/opencode-export.args"
launch_and_wait "$oc" --resume "abc' OR '1'='1" "quote session" >/dev/null
grep -Fxq "abc' OR '1'='1" "$stub_dir/opencode-export.args" \
  || fail "opencode: resume session id did not reach session export verbatim: $(cat "$stub_dir/opencode-export.args")"

# the stream alone completes a turn: 2.x never emits step_finish after the
# closing text, and that must not read as an incomplete turn
out="$(STUB_EXPORT_FAIL=1 STUB_STEPS=2 run_delegate "$oc" "stream only, tool step first")"
task="$(task_of "$out")"
res="$(run_delegate "$oc" --wait "$task" --poll-timeout 30)"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: a 2.x stream without a closing step_finish was not complete: $res"
grep -q <<<"$res" '^WORKER: done$' || fail "opencode: 2.x stream report not parsed: $res"

# a turn that ended on a tool step is incomplete even when the export cannot be read
out="$(STUB_EXPORT_FAIL=1 STUB_NO_FINAL=1 run_delegate "$oc" "stream only, no final text")"
task="$(task_of "$out")"
set +e
run_delegate "$oc" --wait "$task" --poll-timeout 30 >/dev/null
code=$?
set -e
[ "$code" -eq 4 ] || fail "opencode: a stream ending on a tool step should exit 4, got $code"

# a resumed attempt reports its own turn, never the session's earlier final answer
out="$(run_delegate "$oc" run --json "first turn for resume")"
res_task="$(echo "$out" | jq -r .task_id)"
out="$(STUB_NO_FINAL=1 STUB_EXPORT_FAIL=0 run_delegate "$oc" retry "$res_task" --reason "baseline check" "second turn")"
set +e
STUB_NO_FINAL=1 run_delegate "$oc" wait "$res_task" --poll-timeout 30 >/dev/null
code=$?
set -e
[ "$code" -eq 4 ] || fail "opencode: resumed attempt adopted the previous turn's final answer (exit $code)"
run_delegate "$oc" decide "$res_task" reject --reason "baseline fixture" >/dev/null || true

# provider errors arrive in the 2.x stream, not on stderr, and still classify
out="$(STUB_STREAM_ERROR='Unauthorized: invalid api key' run_delegate "$oc" "auth failure")"
task="$(task_of "$out")"
# wait returns early on a stream error; the runner finalizes just after. Poll
# for the classification itself: result.json lands before task.json is
# classified, and a loaded single-core runner can take well over 10 seconds.
for _ in $(seq 1 600); do
  [ "$(jq -r '.failure_class // empty' "$(taskdir_of "$task")/task.json" 2>/dev/null)" != "" ] && break
  sleep 0.1
done
jq -e '.failure_class == "authentication_error" and .recommended_action == "repair_infrastructure"' \
  "$(taskdir_of "$task")/task.json" >/dev/null \
  || fail "opencode: stream-reported auth error misclassified: $(jq -c '{failure_class, recommended_action}' "$(taskdir_of "$task")/task.json")"

# --cwd runs the worker in that tree: 2.x has no --dir, so it is never passed
: >"$stub_dir/opencode.args"
: >"$stub_dir/opencode.pwd"
cwd_repo="$stub_dir/work-cwd"
mkdir -p "$cwd_repo"
out="$(cd "$stub_dir" && run_delegate "$oc" run --json --cwd work-cwd "cwd task")"
cwd_task="$(echo "$out" | jq -r .task_id)"
grep -q -- '--dir' "$stub_dir/opencode.args" && fail "opencode: passed --dir, which 2.x rejects: $(cat "$stub_dir/opencode.args")"
[ "$(tail -1 "$stub_dir/opencode.pwd")" = "$cwd_repo" ] \
  || fail "opencode: worker did not run in --cwd: $(cat "$stub_dir/opencode.pwd")"
jq -e --arg d "$cwd_repo" '.cwd == $d' "$(taskdir_of "$cwd_task")/task.json" >/dev/null \
  || fail "opencode: relative --cwd not recorded as an absolute path: $(jq -r .cwd "$(taskdir_of "$cwd_task")/task.json")"
# and a retry from anywhere else reuses that tree, still without --dir
: >"$stub_dir/opencode.pwd"
(cd / && run_delegate "$oc" retry "$cwd_task" --reason "cwd retry" "again" >/dev/null)
run_delegate "$oc" wait "$cwd_task" --poll-timeout 30 >/dev/null
[ "$(tail -1 "$stub_dir/opencode.pwd")" = "$cwd_repo" ] \
  || fail "opencode: retry did not run in the Task's tree: $(cat "$stub_dir/opencode.pwd")"
grep -q -- '--dir' "$stub_dir/opencode.args" && fail "opencode: retry passed --dir: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" decide "$cwd_task" accept --reason "cwd fixture" >/dev/null

# a --cwd that does not exist is a usage error before any Task exists
set +e
run_delegate "$oc" --cwd "$stub_dir/no-such-dir" "task" >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: missing --cwd should exit 2, got $code"

# OpenCode 1.x is refused as infrastructure before a Task exists or the CLI runs
: >"$stub_dir/opencode.args"
set +e
msg="$(STUB_VERSION=1.18.32 run_delegate "$oc" "old cli" 2>&1)"
code=$?
set -e
[ "$code" -eq 127 ] || fail "opencode: OpenCode 1.x should exit 127, got $code"
grep -q <<<"$msg" 'needs OpenCode 2' || fail "opencode: unsupported-version error unclear: $msg"
[ ! -s "$stub_dir/opencode.args" ] || fail "opencode: launched a worker on an unsupported CLI"

# the session id is recorded before the stream says anything, so a cancel
# during a slow first response still leaves something to resume
out="$(STUB_SESSION=ses_silent STUB_SILENT_SLEEP=30 run_delegate "$oc" start "silent start")"
task="$(task_of "$out")"
for _ in $(seq 1 60); do
  [ "$(jq -r '.session_id // ""' "$(taskdir_of "$task")/task.json")" = "ses_silent" ] && break
  sleep 0.5
done
set +e
run_delegate "$oc" cancel "$task" >/dev/null
set -e
jq -e '.session_id == "ses_silent"' "$(taskdir_of "$task")/task.json" >/dev/null \
  || fail "opencode: session not discovered before the first stream event: $(jq -c '{session_id}' "$(taskdir_of "$task")/task.json")"

# `help` is a subcommand, not a task
out="$(run_delegate "$oc" help)"
grep -q <<<"$out" 'Legacy forms still accepted' || fail "opencode: help subcommand did not print usage: $out"

# --- usage errors ------------------------------------------------------------

# --save-default without --model is a usage error
if run_delegate "$oc" --save-default "task" >/dev/null 2>&1; then
  fail "opencode: --save-default without --model should exit nonzero"
fi

# missing spec fails with usage error
if run_delegate "$oc" --model x/y >/dev/null 2>&1; then
  fail "opencode: missing spec should exit nonzero"
fi

# `resume` without a session id is a usage error
if run_delegate "$oc" resume >/dev/null 2>&1; then
  fail "opencode: resume without a session id should exit nonzero"
fi

# waiting on an unknown task fails with exit 2
set +e
run_delegate "$oc" --wait no-such-task >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: unknown task should exit 2, got $code"

# missing CLI fails loudly with 127 and points at --doctor
set +e
msg="$(STUB_DIR="$stub_dir" PATH="/usr/bin:/bin" bash "$oc" "task" 2>&1)"
code=$?
set -e
[ "$code" -eq 127 ] || fail "opencode: missing CLI should exit 127, got $code"
grep -q <<<"$msg" 'doctor' || fail "opencode: missing-CLI error should mention --doctor: $msg"

# --- explicit operations ----------------------------------------------------

# `start` is the async half of the API and matches the legacy launch form
: >"$stub_dir/opencode.args"
out="$(STUB_SLEEP=4 run_delegate "$oc" start --model async/model "async task")"
task="$(task_of "$out")"
[ -n "$task" ] || fail "opencode: start printed no task id: $out"

# `status` reports the running task without blocking on it
set +e
res="$(run_delegate "$oc" status "$task")"
code=$?
set -e
[ "$code" -eq 3 ] || fail "opencode: status of a running task should exit 3, got $code"
grep -q <<<"$res" '^RUNNING' || fail "opencode: status of a running task lacks RUNNING: $res"

# ... and `wait` then blocks until it is done
res="$(run_delegate "$oc" wait "$task" --poll-timeout 30)"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: start/wait flow did not finish clean: $res"
set +e
res="$(run_delegate "$oc" status "$task")"
code=$?
set -e
[ "$code" -eq 0 ] || fail "opencode: status of a finished task should exit 0, got $code"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: status of a finished task lacks the result: $res"

# `run` blocks and returns the result in one call
: >"$stub_dir/opencode.args"
res="$(run_delegate "$oc" run --model blocking/model "blocking task")"
grep -q <<<"$res" '^TASK: task_' || fail "opencode: run did not report its task id: $res"
grep -q <<<"$res" '^EXIT: 0$' || fail "opencode: run did not block through completion: $res"
grep -q <<<"$res" '^WORKER: done$' || fail "opencode: run lost the report: $res"
grep -q <<<"$res" 'stub check -> pass' || fail "opencode: run lost the report body: $res"
grep -q -- '--model blocking/model' "$stub_dir/opencode.args" || fail "opencode: run dropped --model"

# `retry --new-session` deliberately abandons the session
: >"$stub_dir/opencode.args"
task="$(run_delegate "$oc" run --json "session reset" | jq -r .task_id)"
run_delegate "$oc" retry "$task" --new-session --reason "session context is poisoned" "start over" >/dev/null
run_delegate "$oc" wait "$task" --poll-timeout 30 >/dev/null
jq -e '.session_reused == false' "$(taskdir_of "$task")/attempts/attempt_002/meta.json" >/dev/null \
  || fail "opencode: --new-session still reused the session"

# --- machine-readable output ------------------------------------------------

# start --json describes the running task
out="$(run_delegate "$oc" start --json --model json/model "json task")"
echo "$out" | jq -e '.state == "running"' >/dev/null || fail "opencode: start --json state wrong: $out"
echo "$out" | jq -e '.model == "json/model"' >/dev/null || fail "opencode: start --json model wrong: $out"
echo "$out" | jq -e '.agent == "workflow-worker"' >/dev/null || fail "opencode: start --json agent wrong: $out"
echo "$out" | jq -e '.session_id == null or .session_id == "ses_oc1"' >/dev/null \
  || fail "opencode: start --json exposed an invalid session: $out"
echo "$out" | jq -e '.task_id | startswith("task_")' >/dev/null || fail "opencode: start --json task_id wrong: $out"
echo "$out" | jq -e '.job_id == .task_id' >/dev/null || fail "opencode: job_id alias missing: $out"
echo "$out" | jq -e '.cwd != null' >/dev/null || fail "opencode: start --json cwd missing: $out"
task="$(echo "$out" | jq -r .task_id)"
echo "$out" | jq -e '.launched_by == "shell" and .launch_agent_id == null' >/dev/null \
  || fail "opencode: a shell launch is not marked shell: $out"

# The Claude Code mod marks its launches; show and --json carry the marker.
out="$(run_delegate "$oc" start --json --launched-by claude-mod --agent-id agent_a1b2 "mod task")"
mt="$(echo "$out" | jq -r .task_id)"
echo "$out" | jq -e '.launched_by == "claude-mod" and .launch_agent_id == "agent_a1b2"' >/dev/null \
  || fail "opencode: start --json missing the launch marker: $out"
run_delegate "$oc" show --json "$mt" | jq -e '.launched_by == "claude-mod" and .launch_agent_id == "agent_a1b2"' >/dev/null \
  || fail "opencode: show --json missing the launch marker"
run_delegate "$oc" show "$mt" | grep -q '^LAUNCHED BY: claude-mod agent=agent_a1b2$' \
  || fail "opencode: show missing the launch marker"
if run_delegate "$oc" start --launched-by 'bad name' "x" >/dev/null 2>&1; then fail "opencode: bad --launched-by accepted"; fi
run_delegate "$oc" wait "$mt" >/dev/null 2>&1 || true

# wait --json describes the completed task
res="$(run_delegate "$oc" wait "$task" --json --poll-timeout 30)"
echo "$res" | jq -e '.state == "completed"' >/dev/null || fail "opencode: wait --json state wrong: $res"
echo "$res" | jq -e '.exit_code == 0' >/dev/null || fail "opencode: wait --json exit_code wrong: $res"
echo "$res" | jq -e '.session_id == "ses_oc1"' >/dev/null || fail "opencode: wait --json session wrong: $res"
echo "$res" | jq -e '.cost_usd == 0.0042' >/dev/null || fail "opencode: wait --json cost wrong: $res"
echo "$res" | jq -e '.report | test("STATUS: DONE")' >/dev/null || fail "opencode: wait --json report wrong: $res"
echo "$res" | jq -e '.changed_files | type == "array"' >/dev/null || fail "opencode: wait --json changed_files not an array: $res"
echo "$res" | jq -e '.outcome | has("transport") and has("worker") and has("verification") and has("supervisor")' >/dev/null \
  || fail "opencode: wait --json lacks the four outcome dimensions: $res"

# changed_files reports what the worker touched in the worktree
work_repo="$stub_dir/work"
mkdir -p "$work_repo"
git -C "$work_repo" init -q
res="$(cd "$work_repo" && run_delegate "$oc" run --json "touch-artifact")"
echo "$res" | jq -e '.changed_files | index("worker-artifact.txt")' >/dev/null \
  || fail "opencode: changed_files did not report the worker's new file: $res"

# the tree diff is split, never filtered: the worker's own list attributes part
# of it, and the rest is reported as unattributed rather than dropped. The
# reported path is backticked and annotated, as real workers write it.
split_repo="$stub_dir/work-split"
mkdir -p "$split_repo"
git -C "$split_repo" init -q
res="$(cd "$split_repo" && STUB_FILES='- `worker-artifact.txt` (new — placeholder)' \
  run_delegate "$oc" run --json "touch-two")"
echo "$res" | jq -e '(.changed_files | index("worker-artifact.txt")) and (.changed_files | index("other-artifact.txt"))' >/dev/null \
  || fail "opencode: changed_files must keep the whole tree diff: $res"
echo "$res" | jq -e '.worker_attributed_files == ["worker-artifact.txt"]' >/dev/null \
  || fail "opencode: backticked/annotated worker path was not attributed: $(echo "$res" | jq -c '{worker_attributed_files, unattributed_files}')"
echo "$res" | jq -e '.unattributed_files == ["other-artifact.txt"]' >/dev/null \
  || fail "opencode: file the worker did not report is not flagged unattributed: $res"

# a worker that reports no files at all must not empty the supervisor's review
prose_repo="$stub_dir/work-prose"
mkdir -p "$prose_repo"
git -C "$prose_repo" init -q
res="$(cd "$prose_repo" && STUB_FILES='- Stage 1 core domain files' \
  run_delegate "$oc" run --json "touch-artifact")"
echo "$res" | jq -e '(.changed_files | length) > 0 and (.worker_attributed_files | length) == 0' >/dev/null \
  || fail "opencode: prose FILES_CHANGED must attribute nothing yet keep the diff: $res"

# a sibling delegation still editing the same tree also blocks verification:
# the one-per-worktree rule used to guarantee this implicitly
sib_repo="$stub_dir/work-sibling"
mkdir -p "$sib_repo"
git -C "$sib_repo" init -q
done_out="$(cd "$sib_repo" && run_delegate "$oc" run --json "quick task")"
done_task="$(echo "$done_out" | jq -r .task_id)"

# a live sibling, planted rather than raced: a Task in the same tree whose
# current attempt has not written a result
sib_task="task_sibling_live"
sib_dir="$(taskdir_of "$sib_task")"
mkdir -p "$sib_dir/attempts/attempt_001"
jq -n --arg cwd "$sib_repo" \
  '{schema: 2, task_id: "task_sibling_live", state: "running", cwd: $cwd,
    current_attempt: "attempt_001", attempt_count: 1}' >"$sib_dir/task.json"

set +e
msg="$(cd "$sib_repo" && run_delegate "$oc" verify "$done_task" -- true 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: verify with a live sibling in the tree should exit 2, got $code"
grep -q <<<"$msg" "$sib_task" || fail "opencode: verify refusal must name the blocking Task: $msg"

# a live Task in a DIFFERENT tree must not block it
jq -n '{schema: 2, task_id: "task_sibling_live", state: "running", cwd: "/nonexistent/other/tree",
        current_attempt: "attempt_001", attempt_count: 1}' >"$sib_dir/task.json"
(cd "$sib_repo" && run_delegate "$oc" verify "$done_task" -- true) >/dev/null \
  || fail "opencode: a live Task in another tree must not block verification"
rm -rf "$sib_dir"

# --- event-driven wait ------------------------------------------------------

# wait returns early when the provider goes quiet for longer than the stall
# threshold, with its own exit code: exit 3 tells the supervisor to poll again,
# which for a stall would spin until the hard timeout
stall_repo="$stub_dir/work-stall"
mkdir -p "$stall_repo"
git -C "$stall_repo" init -q
export STUB_SLEEP=25
out="$(cd "$stall_repo" && run_delegate "$oc" start "stalling task")"
unset STUB_SLEEP
stall_task="$(task_of "$out")"
stall_dir="$(taskdir_of "$stall_task")"
stall_adir="$stall_dir/attempts/attempt_001"
# the provider recorded nothing for an hour
jq -n --argjson t "$(( ($(date +%s) - 3600) * 1000 ))" '[{time_created: $t, type: "text"}]' \
  >"$stall_adir/provider-progress.json"
set +e
res="$(run_delegate "$oc" wait "$stall_task" --poll-timeout 30 --stall-seconds 5)"
code=$?
set -e
[ "$code" -eq 5 ] || fail "opencode: a stalled wait should exit 5, got $code: $res"
grep -q <<<"$res" 'returned=stalled' || fail "opencode: stalled return is indistinguishable from a poll timeout: $res"

# and it is return-only: the attempt is left running, never cancelled
set +e
res="$(run_delegate "$oc" status "$stall_task" --json)"
set -e
echo "$res" | jq -e '.task_state != "cancelled" and .outcome.transport != "cancelled"' >/dev/null \
  || fail "opencode: a stalled wait must not cancel the attempt: $res"
if grep -q 'attempt_cancelled' "$stall_dir/events.jsonl"; then
  fail "opencode: a stalled wait recorded a cancellation"
fi

# --no-stall-return restores plain blocking, which is what `run` relies on
set +e
res="$(run_delegate "$oc" wait "$stall_task" --poll-timeout 2 --stall-seconds 5 --no-stall-return)"
code=$?
set -e
[ "$code" -eq 3 ] || fail "opencode: --no-stall-return should poll out with 3, got $code"

# a provider error in the stream also returns early
echo '{"type":"error","sessionID":"ses_oc1","error":{"name":"APIError","data":{"statusCode":403}}}' \
  >>"$stall_adir/raw.jsonl"
set +e
res="$(run_delegate "$oc" wait "$stall_task" --poll-timeout 30 --stall-seconds 99999)"
code=$?
set -e
grep -q <<<"$res" 'returned=provider_error' || fail "opencode: provider error did not end the wait: $res"
run_delegate "$oc" cancel "$stall_task" >/dev/null 2>&1 || true

# --- wait --any -------------------------------------------------------------

any_repo="$stub_dir/work-any"
mkdir -p "$any_repo"
git -C "$any_repo" init -q
done_a="$(cd "$any_repo" && run_delegate "$oc" run --json "any task a" | jq -r .task_id)"

# a live Task, planted so the table has one of each
live_task="task_any_live"
live_dir="$(taskdir_of "$live_task")"
mkdir -p "$live_dir/attempts/attempt_001"
jq -n --arg cwd "$any_repo" '{schema: 2, task_id: "task_any_live", state: "running", cwd: $cwd,
    current_attempt: "attempt_001", attempt_count: 1}' >"$live_dir/task.json"
jq -n --argjson t "$(date +%s)" '{started_epoch: $t, kind: "initial"}' \
  >"$live_dir/attempts/attempt_001/meta.json"

# one terminal Task among them means there is something to look at: exit 0
set +e
res="$(run_delegate "$oc" wait --any "$done_a" "$live_task" --poll-timeout 1)"
code=$?
set -e
[ "$code" -eq 0 ] || fail "opencode: wait --any with a finished task should exit 0, got $code: $res"
grep -q <<<"$res" "$done_a" || fail "opencode: wait --any table omits a task: $res"
grep -q <<<"$res" "$live_task" || fail "opencode: wait --any table omits the running task: $res"

# all still running: exit 3
set +e
res="$(run_delegate "$oc" wait --any "$live_task" --poll-timeout 1)"
code=$?
set -e
[ "$code" -eq 3 ] || fail "opencode: wait --any with nothing terminal should exit 3, got $code"

# --json returns one object per task
res="$(run_delegate "$oc" wait --any "$done_a" "$live_task" --poll-timeout 1 --json)"
echo "$res" | jq -e 'length == 2 and (.[0] | has("task_id"))' >/dev/null \
  || fail "opencode: wait --any --json is not one object per task: $res"

# an unknown id is an error, not a silently short table
set +e
run_delegate "$oc" wait --any "$done_a" task_does_not_exist >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: wait --any with an unknown task should exit 2, got $code"

# --any without wait must not fall through to a launch
set +e
msg="$(run_delegate "$oc" --any "$done_a" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: bare --any should exit 2, got $code: $msg"
rm -rf "$live_dir"

# --- stale-Task note --------------------------------------------------------

# a Task that finished and never got a decision is invisible until someone goes
# looking; say so, but only for the tree in front of us, and only on stderr
note_repo="$stub_dir/work-note"
other_repo="$stub_dir/work-note-other"
mkdir -p "$note_repo" "$other_repo"
git -C "$note_repo" init -q
git -C "$other_repo" init -q
note_task="$(cd "$note_repo" && run_delegate "$oc" run --json "undecided task" | jq -r .task_id)"

err="$(cd "$note_repo" && run_delegate "$oc" list 2>&1 >/dev/null)"
grep -q <<<"$err" "$note_task" || fail "opencode: no note about the undecided Task in its own tree: $err"
grep -q <<<"$err" '^NOTE: 1 Task' || fail "opencode: the note miscounts pending Tasks: $err"

# A backlog stays visible without dumping every Task id on each invocation.
for n in 1 2 3 4 5 6; do
  synthetic="$stub_dir/state/workflow-skills/subagents/task_00000000-000000-$n"
  mkdir -p "$synthetic"
  jq --arg id "task_00000000-000000-$n" '.task_id = $id' "$(taskdir_of "$note_task")/task.json" >"$synthetic/task.json"
done
err="$(cd "$note_repo" && run_delegate "$oc" list 2>&1 >/dev/null)"
grep -q <<<"$err" '^NOTE: 7 Task' || fail "opencode: backlog note miscounts Tasks: $err"
grep -q <<<"$err" '+4 more; delegate.sh list --active' || fail "opencode: backlog note lacks the lookup command: $err"
[ "$(printf '%s' "$err" | wc -c)" -lt 250 ] || fail "opencode: backlog note prints too many Task ids: $err"
for n in 1 2 3 4 5 6; do
  rm -r "$stub_dir/state/workflow-skills/subagents/task_00000000-000000-$n"
done

err="$(cd "$note_repo" && run_delegate "$oc" status "$note_task" 2>&1 >/dev/null)"
[ -z "$err" ] || fail "opencode: status repeated a backlog note: $err"

# a different tree must not be nagged about it
err="$(cd "$other_repo" && run_delegate "$oc" list 2>&1 >/dev/null)"
grep -q <<<"$err" "$note_task" && fail "opencode: undecided Task leaked into another tree's note: $err"

# and a launch's --json stdout stays parseable while the note is printed
out="$(cd "$note_repo" && run_delegate "$oc" run --json "another task" 2>/dev/null)"
echo "$out" | jq -e '.task_id' >/dev/null || fail "opencode: the note broke --json output: $out"

# once decided, it stops being mentioned
run_delegate "$oc" decide "$note_task" accept --reason "done" >/dev/null
err="$(cd "$note_repo" && run_delegate "$oc" list 2>&1 >/dev/null)"
grep -q <<<"$err" "$note_task" && fail "opencode: a decided Task is still reported as pending: $err"

# --- report rendering -------------------------------------------------------

# a BLOCKED worker's question must survive rendering. Tailing the raw report
# would hide it behind a long CONCERNS list, since QUESTION is second to last.
blocked_task="$(STUB_STATUS=BLOCKED run_delegate "$oc" run --json "blocking task" | jq -r .task_id)"
set +e
res="$(run_delegate "$oc" status "$blocked_task")"
set -e
grep -q <<<"$res" 'QUESTION: ' || fail "opencode: the worker's question is not rendered: $res"
run_delegate "$oc" decide "$blocked_task" accept --reason "fixture" >/dev/null

# --full restores the report verbatim
set +e
res="$(run_delegate "$oc" status "$blocked_task" --full)"
set -e
grep -q <<<"$res" 'STATUS: BLOCKED' || fail "opencode: --full did not restore the raw report: $res"

# a fallback report is raw provider JSONL: a handful of lines, tens of
# kilobytes. A line-count cap alone would print all of it.
long_task="$(run_delegate "$oc" run --json "long report task" | jq -r .task_id)"
long_res="$(taskdir_of "$long_task")/attempts/attempt_001/result.json"
jq --arg r "$(printf 'x%.0s' $(seq 1 9000))" '.report = $r | .worker_verification = null
  | .worker_concerns = null | .worker_question = null' "$long_res" >"$long_res.tmp"
mv "$long_res.tmp" "$long_res"
set +e
res="$(run_delegate "$oc" status "$long_task")"
set -e
[ "$(printf '%s' "$res" | wc -c)" -lt 3000 ] \
  || fail "opencode: a single huge report line was not capped ($(printf '%s' "$res" | wc -c) bytes)"
grep -q <<<"$res" 'truncated to the last 2000 characters' \
  || fail "opencode: byte truncation is not announced: $res"
set +e
res="$(run_delegate "$oc" status "$long_task" --full)"
set -e
[ "$(printf '%s' "$res" | wc -c)" -gt 9000 ] || fail "opencode: --full did not restore the long report"
run_delegate "$oc" decide "$long_task" accept --reason "fixture" >/dev/null

# --json is never truncated, whatever the human view does
res="$(run_delegate "$oc" status "$blocked_task" --json)"
echo "$res" | jq -e '.report | contains("STATUS: BLOCKED")' >/dev/null \
  || fail "opencode: --json must carry the whole report: $res"

# --- legacy state ------------------------------------------------------------

# pre-Task job directories are readable and clearly labelled, never reinterpreted
legacy_dir="$stub_dir/state/workflow-skills/subagents/opencode-20200101-120000"
mkdir -p "$legacy_dir"
echo "done 0" >"$legacy_dir/status"
printf 'SESSION: ses_old\nEXIT: 0\n--- REPORT ---\nold job report\n' >"$legacy_dir/result.txt"
res="$(run_delegate "$oc" status opencode-20200101-120000)"
grep -q <<<"$res" '^LEGACY JOB:' || fail "opencode: legacy job not labelled: $res"
grep -q <<<"$res" 'old job report' || fail "opencode: legacy job report lost: $res"
run_delegate "$oc" status opencode-20200101-120000 --json | jq -e '.legacy == true' >/dev/null \
  || fail "opencode: legacy job not flagged in JSON"
run_delegate "$oc" list --json | jq -e 'map(select(.task_id == "opencode-20200101-120000")) | length == 0' >/dev/null \
  || fail "opencode: legacy job listed as a Task"

# A historical attempt can have a valid final stream but a saved no_report.
# recover restores the worker result without changing an accepted decision.
recovery_task="$(run_delegate "$oc" run --json "recover saved report" | jq -r .task_id)"
recovery_dir="$(taskdir_of "$recovery_task")"
run_delegate "$oc" decide "$recovery_task" accept --reason "fixture accepted" >/dev/null
jq '.worker = "no_report" | .failure_class = "no_final_report" | .recommended_action = "resume_same_session" | .report = "old progress"' \
  "$recovery_dir/attempts/attempt_001/result.json" >"$recovery_dir/attempts/attempt_001/result.json.tmp"
mv "$recovery_dir/attempts/attempt_001/result.json.tmp" "$recovery_dir/attempts/attempt_001/result.json"
jq '.outcome.worker = "no_report" | .failure_class = "no_final_report"' "$recovery_dir/task.json" >"$recovery_dir/task.json.tmp"
mv "$recovery_dir/task.json.tmp" "$recovery_dir/task.json"
run_delegate "$oc" recover --reports-only --json | jq -e --arg id "$recovery_task" \
  'any(.[]; .task_id == $id and (.reconciliation | contains("report_recovered")))' >/dev/null \
  || fail "opencode: recover did not find a saved final stream"
jq -e '.state == "accepted" and .outcome.worker == "done" and .outcome.supervisor == "accepted"' \
  "$recovery_dir/task.json" >/dev/null || fail "opencode: recover changed the supervisor decision"
jq -e '.worker == "done" and (.report | contains("STATUS: DONE"))' \
  "$recovery_dir/attempts/attempt_001/result.json" >/dev/null || fail "opencode: recover lost the final report"
before_events="$(wc -l <"$recovery_dir/events.jsonl")"
# Simulate a crash after result.json was written but before Task and event sync.
jq '.outcome.worker = "no_report"' "$recovery_dir/task.json" >"$recovery_dir/task.json.tmp"
mv "$recovery_dir/task.json.tmp" "$recovery_dir/task.json"
jq -c 'select(.type != "result_recovered")' "$recovery_dir/events.jsonl" >"$recovery_dir/events.jsonl.tmp"
mv "$recovery_dir/events.jsonl.tmp" "$recovery_dir/events.jsonl"
run_delegate "$oc" recover --reports-only --json >/dev/null
jq -e '.state == "accepted" and .outcome.worker == "done"' "$recovery_dir/task.json" >/dev/null \
  || fail "opencode: recover did not finish an interrupted report repair"
[ "$(wc -l <"$recovery_dir/events.jsonl")" -eq "$before_events" ] \
  || fail "opencode: recover did not restore one result_recovered event"
run_delegate "$oc" recover --reports-only --json >/dev/null
[ "$(wc -l <"$recovery_dir/events.jsonl")" -eq "$before_events" ] \
  || fail "opencode: repeated recover duplicated result_recovered"

# --- researcher role: read-only agent, its own model, kept for life ----------

# the researcher model falls back to the worker model, then wins when set
printf 'OPENCODE_SUBAGENT_MODEL=stub/worker\n' >"$conf_file"
run_delegate "$oc" policy --json | jq -e '.research_model == "stub/worker"' >/dev/null \
  || fail "opencode: research model does not fall back to the worker model"
printf 'OPENCODE_SUBAGENT_MODEL=stub/worker\nOPENCODE_SUBAGENT_RESEARCH_MODEL=stub/research\n' >"$conf_file"
out="$(run_delegate "$oc" policy)"
grep -q <<<"$out" '^RESEARCH_MODEL: stub/research$' || fail "opencode: research model not reported: $out"
rm -f "$stub_dir/opencode.args"
out="$(STUB_SESSION=ses_research run_delegate "$oc" start --role researcher "survey the parser")"
rtask="$(task_of "$out")"
run_delegate "$oc" --wait "$rtask" --poll-timeout 30 >/dev/null
grep -qE -- '--agent workflow-researcher --model stub/research --title workflow-researcher task_' "$stub_dir/opencode.args" \
  || fail "opencode: researcher did not launch its agent and model: $(cat "$stub_dir/opencode.args")"
[ -f "$stub_dir/config/opencode/agent/workflow-researcher.md" ] || fail "opencode: researcher agent not synced"
grep -q '^  edit: deny$' "$stub_dir/config/opencode/agent/workflow-researcher.md" || fail "opencode: researcher can edit"
jq -e '.agent == "workflow-researcher" and .model == "stub/research"' "$(taskdir_of "$rtask")/task.json" >/dev/null \
  || fail "opencode: researcher role not persisted on the Task"
# a retry keeps the role without --role, and refuses to switch it
rm -f "$stub_dir/opencode.args"
run_delegate "$oc" retry "$rtask" --reason "cite sources" "add citations" >/dev/null
run_delegate "$oc" --wait "$rtask" --poll-timeout 30 >/dev/null
grep -qE -- '--agent workflow-researcher --model stub/research' "$stub_dir/opencode.args" \
  || fail "opencode: retry dropped the researcher role: $(cat "$stub_dir/opencode.args")"
set +e
msg="$(run_delegate "$oc" retry "$rtask" --role worker --reason "edit now" "change it" 2>&1)"
code=$?
bad="$(run_delegate "$oc" start --role editor "x" 2>&1)"
bad_code=$?
set -e
[ "$code" -eq 2 ] && grep -q <<<"$msg" 'runs the researcher role' \
  || fail "opencode: retry switched roles ($code): $msg"
[ "$bad_code" -eq 2 ] && grep -q <<<"$bad" 'invalid --role' || fail "opencode: unknown role accepted ($bad_code): $bad"
# a researcher's findings are the deliverable: status shows its report whole
out="$(run_delegate "$oc" status "$rtask")"
grep -q <<<"$out" '^STATUS: DONE' || fail "opencode: researcher status hid the full report: $out"
run_delegate "$oc" decide "$rtask" accept --reason "researcher fixture" >/dev/null
# the researcher's shell rules, replayed the way OpenCode 2.x applies them:
# each command of a compound line on its own, last matching rule wins
python3 - "$repo_root/skills/opencode-subagent/agents/workflow-researcher.md" <<'PY' || fail "opencode: researcher shell rules admit a write, exec or leak"
import fnmatch, re, sys
text = open(sys.argv[1]).read().split("---")[1]
rules, inside = [], False
for line in text.splitlines():
    if line.strip() == "bash:":
        inside = True
        continue
    if inside:
        m = re.match(r'^    "(.*)": (allow|deny)$', line)
        if m:
            rules.append((m.group(1), m.group(2)))
        elif line.startswith("  ") and not line.startswith("    ") and not line.lstrip().startswith("#"):
            break
def allowed(command):
    for part in re.split(r"\s*(?:;|&&|\|\||\||\n)\s*", command):
        verdict = "deny"
        for pattern, action in rules:
            if fnmatch.fnmatchcase(part.strip(), pattern):
                verdict = action
        if verdict != "allow":
            return False
    return True
must_allow = ["git status", "git diff", "git diff origin/main...HEAD", "git log --oneline -5", "git show HEAD:README.md",
              "git blame -L 1,20 a.py", "git ls-files", "git rev-parse HEAD", "git merge-base HEAD origin/main",
              "gh pr view 12 --comments", "gh pr diff 12", "gh issue view 7"]
must_deny = ["touch x", "ls; touch x", "git log | tee x", "echo hi > x", "cat .env", "git diff > x", "ls && touch x",
             "git difftool -y -x 'touch /tmp/pwn' HEAD~1", "sort -o README.md /dev/null", "uniq a b",
             "sort -S1 --compress-program=sh a", "find . -fprint x", "rg --pre touch x .", "git grep -O vi x",
             "git diff --output=x", "git log --output=x", "git diff --ext-diff", "git diff --no-index /etc/passwd /dev/null",
             "git show HEAD:.env", "echo $OPENAI_API_KEY", "git log $(touch x)", "git log `touch x`", "jq -n env",
             "grep -rn API_KEY .", "cat ~/.local/share/opencode/auth.json", "git -c core.pager=sh log",
             "git diff --textconv", "git log < x", "gh pr merge 12", "gh api -X POST repos/x/y/issues",
             "git status & touch x", "git status &"]
bad = [c for c in must_allow if not allowed(c)] + [c for c in must_deny if allowed(c)]
if bad or not rules or rules[0] != ("*", "deny"):
    print("wrong verdicts:", bad, "rules:", rules[:2])
    sys.exit(1)
PY
# resuming the closed researcher session keeps the researcher, and refuses the worker
rm -f "$stub_dir/opencode.args"
out="$(STUB_SESSION=ses_research run_delegate "$oc" resume ses_research "one more source")"
run_delegate "$oc" --wait "$(task_of "$out")" --poll-timeout 30 >/dev/null
grep -qE -- '--agent workflow-researcher --model stub/research --session ses_research' "$stub_dir/opencode.args" \
  || fail "opencode: resume handed a researcher session to another role: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" decide "$(task_of "$out")" accept --reason "resume fixture" >/dev/null
set +e
msg="$(run_delegate "$oc" start --resume ses_research --role worker "edit it" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] && grep -q <<<"$msg" 'ran the researcher role' \
  || fail "opencode: start --resume switched a session's role ($code): $msg"
# --save-default with --role researcher sets the researcher model, not the worker's
stask="$(task_of "$(run_delegate "$oc" start --role researcher --model stub/saved-research --save-default "x")")"
grep -q '^OPENCODE_SUBAGENT_RESEARCH_MODEL=stub/saved-research$' "$conf_file" \
  || fail "opencode: --save-default --role researcher did not set the research model: $(cat "$conf_file")"
grep -q '^OPENCODE_SUBAGENT_MODEL=stub/worker$' "$conf_file" || fail "opencode: researcher --save-default touched the worker model"
run_delegate "$oc" --wait "$stask" --poll-timeout 30 >/dev/null
run_delegate "$oc" decide "$stask" accept --reason "save-default fixture" >/dev/null

rm -f "$conf_file"

# --- repo config -------------------------------------------------------------

# A repo file layers over the global one per key, and the CLI flag wins over
# both. `config` reports each value with the file it came from.
cfg_repo="$stub_dir/repo-cfg"
mkdir -p "$cfg_repo/sub/deeper" "$cfg_repo/.workflow-skills"
git -C "$cfg_repo" init -q
mkdir -p "$(dirname "$conf_file")"
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=explicit\nOPENCODE_SUBAGENT_MODEL=global/model\nOPENCODE_SUBAGENT_STALL_SECONDS=111\n' >"$conf_file"
cfg_file="$cfg_repo/.workflow-skills/subagents.conf"
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\nOPENCODE_SUBAGENT_MODEL=repo/model\nOPENCODE_SUBAGENT_RESEARCH_MODEL=repo/research\n' >"$cfg_file"

cfg="$(cd "$cfg_repo" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$cfg_file" \
  '.OPENCODE_SUBAGENT_DELEGATION_POLICY == {value: "auto", source: $f}' >/dev/null \
  || fail "opencode: repo policy did not win: $cfg"
echo "$cfg" | jq -e --arg f "$cfg_file" \
  '.OPENCODE_SUBAGENT_MODEL == {value: "repo/model", source: $f}
   and .OPENCODE_SUBAGENT_RESEARCH_MODEL == {value: "repo/research", source: $f}' >/dev/null \
  || fail "opencode: repo models did not beat the global one: $cfg"
# a key the repo file lacks still comes from the global file, and the built-in
# default fills the rest
echo "$cfg" | jq -e --arg f "$conf_file" \
  '.OPENCODE_SUBAGENT_STALL_SECONDS == {value: "111", source: $f}
   and .OPENCODE_SUBAGENT_RETENTION_DAYS == {value: "90", source: "default"}' >/dev/null \
  || fail "opencode: global values did not survive a repo file: $cfg"

# the flag wins over both
cfg="$(cd "$cfg_repo" && run_delegate "$oc" config --json --model flag/model --stall-seconds 42)"
echo "$cfg" | jq -e '.OPENCODE_SUBAGENT_MODEL == {value: "flag/model", source: "flag"}
                      and .OPENCODE_SUBAGENT_STALL_SECONDS == {value: "42", source: "flag"}' >/dev/null \
  || fail "opencode: CLI flag did not beat the repo config: $cfg"

# the human form names the source file
cfg="$(cd "$cfg_repo" && run_delegate "$oc" config)"
grep -qx "OPENCODE_SUBAGENT_DELEGATION_POLICY=auto  # $cfg_file" <<<"$cfg" \
  || fail "opencode: config does not print the source file: $cfg"
grep -qx 'OPENCODE_SUBAGENT_RAW_RETENTION_DAYS=7  # default' <<<"$cfg" \
  || fail "opencode: config does not print a default source: $cfg"

# a key set to an empty value in the repo file still overrides the global one
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\nOPENCODE_SUBAGENT_MODEL=\n' >"$cfg_file"
cfg="$(cd "$cfg_repo" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$cfg_file" '.OPENCODE_SUBAGENT_MODEL == {value: "", source: $f}' >/dev/null \
  || fail "opencode: an empty repo value did not override the global one: $cfg"
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\nOPENCODE_SUBAGENT_MODEL=repo/model\nOPENCODE_SUBAGENT_RESEARCH_MODEL=repo/research\n' >"$cfg_file"

# the nearest file wins: a subdirectory file replaces the root one, not merges
mkdir -p "$cfg_repo/sub/.workflow-skills"
printf 'OPENCODE_SUBAGENT_MODEL=sub/model\n' >"$cfg_repo/sub/.workflow-skills/subagents.conf"
cfg="$(cd "$cfg_repo/sub/deeper" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$cfg_repo/sub/.workflow-skills/subagents.conf" \
  '.OPENCODE_SUBAGENT_MODEL == {value: "sub/model", source: $f}' >/dev/null \
  || fail "opencode: a subdirectory repo config did not win: $cfg"
rm -rf "$cfg_repo/sub/.workflow-skills"

# a repo file overrides the stall threshold too; the key only the removed router
# read is dropped without a warning
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\nOPENCODE_SUBAGENT_READONLY_AGENTS=repo-reader\nOPENCODE_SUBAGENT_STALL_SECONDS=222\n' >"$cfg_file"
cfg="$(cd "$cfg_repo" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$cfg_file" \
  '.OPENCODE_SUBAGENT_STALL_SECONDS == {value: "222", source: $f}
   and (has("OPENCODE_SUBAGENT_READONLY_AGENTS") | not) and .warnings == []' >/dev/null \
  || fail "opencode: repo stall override or the retired read-only key is wrong: $cfg"
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\nOPENCODE_SUBAGENT_MODEL=repo/model\nOPENCODE_SUBAGENT_RESEARCH_MODEL=repo/research\n' >"$cfg_file"

# retention is global only, and a key no layer knows is inert: both warn
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\nOPENCODE_SUBAGENT_RETENTION_DAYS=3\nNOT_A_KEY=1\n' >"$cfg_file"
err="$(cd "$cfg_repo" && run_delegate "$oc" config 2>&1 >/dev/null)"
grep -qx "WARNING: $cfg_file: OPENCODE_SUBAGENT_RETENTION_DAYS is global only; ignored" <<<"$err" \
  || fail "opencode: a repo retention key was not warned about: $err"
grep -qx "WARNING: $cfg_file: unknown key NOT_A_KEY; ignored" <<<"$err" \
  || fail "opencode: an unknown repo key was not warned about: $err"
cfg="$(cd "$cfg_repo" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e '.OPENCODE_SUBAGENT_RETENTION_DAYS == {value: "90", source: "default"}
                      and (.warnings | length) == 2' >/dev/null \
  || fail "opencode: repo retention/unknown keys were not ignored: $cfg"

# an invalid policy in a repo file is a hard error that names that file
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=sometimes\n' >"$cfg_file"
set +e
msg="$(cd "$cfg_repo" && run_delegate "$oc" config 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: invalid policy in a repo file should exit 2, got $code"
grep -q "invalid OPENCODE_SUBAGENT_DELEGATION_POLICY in $cfg_file" <<<"$msg" \
  || fail "opencode: the invalid-policy error must name the repo file: $msg"

# ... and it blocks a launch from that tree, naming the file that set it
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=off\n' >"$cfg_file"
set +e
msg="$(cd "$cfg_repo" && run_delegate "$oc" --model x/y "blocked task" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: repo policy off should refuse to launch, got $code"
grep -q "$cfg_file" <<<"$msg" || fail "opencode: repo policy off error does not name the file: $msg"
rm -rf "$cfg_repo/.workflow-skills"

# A linked worktree does not receive the ignored repo file: the main worktree's
# applies. A file in the worktree itself wins.
wt_main="$stub_dir/wt-main"
mkdir -p "$wt_main"
git -C "$wt_main" init -q
git -C "$wt_main" -c user.name=t -c user.email=t@t commit --allow-empty -q -m init
mkdir -p "$wt_main/.workflow-skills"
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto\n' >"$wt_main/.workflow-skills/subagents.conf"
git -C "$wt_main" worktree add -q "$stub_dir/wt-linked" -b wt-linked
cfg="$(cd "$stub_dir/wt-linked" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$wt_main/.workflow-skills/subagents.conf" \
  '.OPENCODE_SUBAGENT_DELEGATION_POLICY == {value: "auto", source: $f}' >/dev/null \
  || fail "opencode: a linked worktree did not fall back to the main worktree's config: $cfg"
mkdir -p "$stub_dir/wt-linked/.workflow-skills"
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=explicit\n' >"$stub_dir/wt-linked/.workflow-skills/subagents.conf"
cfg="$(cd "$stub_dir/wt-linked" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$stub_dir/wt-linked/.workflow-skills/subagents.conf" \
  '.OPENCODE_SUBAGENT_DELEGATION_POLICY == {value: "explicit", source: $f}' >/dev/null \
  || fail "opencode: the worktree's own config did not win: $cfg"

# A write from a linked worktree lands in that worktree, never in the main
# worktree's file it only reads as a fallback.
lw_main="$stub_dir/lw-main"
mkdir -p "$lw_main/.workflow-skills"
git -C "$lw_main" init -q
git -C "$lw_main" -c user.name=t -c user.email=t@t commit --allow-empty -q -m init
printf 'OPENCODE_SUBAGENT_DELEGATION_POLICY=off\n' >"$lw_main/.workflow-skills/subagents.conf"
git -C "$lw_main" worktree add -q "$stub_dir/lw-linked" -b lw-linked
( cd "$stub_dir/lw-linked" && run_delegate "$oc" policy auto --repo ) >/dev/null
grep -qx 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto' "$stub_dir/lw-linked/.workflow-skills/subagents.conf" \
  || fail "opencode: --repo from a linked worktree did not write its own file"
grep -qx 'OPENCODE_SUBAGENT_DELEGATION_POLICY=off' "$lw_main/.workflow-skills/subagents.conf" \
  || fail "opencode: --repo from a linked worktree rewrote the main worktree's file"
[ -z "$(git -C "$stub_dir/lw-linked" status --porcelain)" ] \
  || fail "opencode: --repo in a linked worktree dirtied it: $(git -C "$stub_dir/lw-linked" status --porcelain)"

# --repo writes the repo config, creating a directory that ignores itself
rw_repo="$stub_dir/repo-write"
mkdir -p "$rw_repo"
git -C "$rw_repo" init -q
( cd "$rw_repo" && run_delegate "$oc" policy auto --repo ) >/dev/null
rw_cfg="$rw_repo/.workflow-skills/subagents.conf"
grep -qx 'OPENCODE_SUBAGENT_DELEGATION_POLICY=auto' "$rw_cfg" \
  || fail "opencode: policy --repo did not write the repo config"
grep -qxF '*' "$rw_repo/.workflow-skills/.gitignore" \
  || fail "opencode: the repo config directory does not ignore itself"
[ -z "$(git -C "$rw_repo" status --porcelain)" ] \
  || fail "opencode: --repo dirtied the work tree: $(git -C "$rw_repo" status --porcelain)"
(cd "$rw_repo" && run_delegate "$oc" policy) >"$stub_dir/rw-policy.out" 2>&1
grep -q '^DELEGATION_POLICY: auto$' "$stub_dir/rw-policy.out" \
  || fail "opencode: policy --repo was not read back: $(cat "$stub_dir/rw-policy.out")"

# an existing .workflow-skills/ without .gitignore still gets one, so --repo
# never dirties the tree
ig_repo="$stub_dir/repo-ignore"
mkdir -p "$ig_repo/.workflow-skills"
git -C "$ig_repo" init -q
( cd "$ig_repo" && run_delegate "$oc" policy auto --repo ) >/dev/null
grep -qxF '*' "$ig_repo/.workflow-skills/.gitignore" \
  || fail "opencode: --repo did not add .gitignore to an existing directory"
[ -z "$(git -C "$ig_repo" status --porcelain)" ] \
  || fail "opencode: --repo dirtied a tree whose config directory already existed: $(git -C "$ig_repo" status --porcelain)"

# --save-default --repo writes the model there, not to the global file
cp "$conf_file" "$stub_dir/global-before-repo-save.conf"
( cd "$rw_repo" && run_delegate "$oc" run --json --model saved/repo-model --save-default --repo "save in repo" ) >/dev/null
grep -qx 'OPENCODE_SUBAGENT_MODEL=saved/repo-model' "$rw_cfg" \
  || fail "opencode: --save-default --repo did not write the repo model"
cmp -s "$stub_dir/global-before-repo-save.conf" "$conf_file" \
  || fail "opencode: --save-default --repo touched the global config"

# config --repo unset drops the key, and is a no-op when it is already gone
( cd "$rw_repo" && run_delegate "$oc" config --repo unset OPENCODE_SUBAGENT_MODEL ) >/dev/null \
  || fail "opencode: config --repo unset failed"
grep -q '^OPENCODE_SUBAGENT_MODEL=' "$rw_cfg" && fail "opencode: config --repo unset left the key behind"
( cd "$rw_repo" && run_delegate "$oc" config --repo unset OPENCODE_SUBAGENT_MODEL ) >/dev/null \
  || fail "opencode: config --repo unset fails on an absent key"

# --repo needs a work tree, and config --repo needs unset KEY
set +e
msg="$(cd "$stub_dir" && run_delegate "$oc" policy auto --repo 2>&1)"
code=$?
( cd "$rw_repo" && run_delegate "$oc" config --repo >/dev/null 2>&1 )
code2=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: --repo outside a work tree should exit 2, got $code"
grep -q 'git work tree' <<<"$msg" || fail "opencode: --repo outside a work tree lacks an actionable error: $msg"
[ "$code2" -eq 2 ] || fail "opencode: config --repo without unset KEY should exit 2, got $code2"

# A researcher with no model of its own reports the worker's model and source.
printf 'OPENCODE_SUBAGENT_MODEL=only/worker\n' >"$conf_file"
cfg="$(cd "$stub_dir" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e --arg f "$conf_file" \
  '.OPENCODE_SUBAGENT_MODEL == {value: "only/worker", source: $f}
   and .OPENCODE_SUBAGENT_RESEARCH_MODEL == {value: "only/worker", source: $f}' >/dev/null \
  || fail "opencode: an unset research model did not report the worker model: $cfg"
# a model no layer sets is null with source "unset", not "default"
: >"$conf_file"
cfg="$(cd "$stub_dir" && run_delegate "$oc" config --json)"
echo "$cfg" | jq -e '.OPENCODE_SUBAGENT_MODEL == {value: null, source: "unset"}
                      and .OPENCODE_SUBAGENT_RESEARCH_MODEL == {value: null, source: "unset"}' >/dev/null \
  || fail "opencode: unset models were not reported as unset: $cfg"

# A Task's own repo decides its stall threshold, not the caller's: a status read
# from another directory must show A's value.
stall_repo="$stub_dir/repo-stall"
mkdir -p "$stall_repo/.workflow-skills"
git -C "$stall_repo" init -q
printf 'OPENCODE_SUBAGENT_STALL_SECONDS=222\n' >"$stall_repo/.workflow-skills/subagents.conf"
stall_task="$(cd "$stall_repo" && run_delegate "$oc" start --json --model stub/model "stall task" | jq -r .task_id)"
run_delegate "$oc" wait "$stall_task" --poll-timeout 30 >/dev/null
thr="$(cd "$stub_dir" && run_delegate "$oc" status --json "$stall_task" | jq -r .stall_threshold_seconds)"
[ "$thr" = "222" ] \
  || fail "opencode: a status from another directory used the caller's stall threshold: $thr"
thr="$(cd "$stub_dir" && run_delegate "$oc" wait --json "$stall_task" --poll-timeout 5 | jq -r .stall_threshold_seconds)"
[ "$thr" = "222" ] \
  || fail "opencode: a wait from another directory used the caller's stall threshold: $thr"

# A retry runs from anywhere, but the Task's own tree decides its repo config.
retry_repo="$stub_dir/repo-retry"
mkdir -p "$retry_repo/.workflow-skills"
git -C "$retry_repo" init -q
printf 'OPENCODE_SUBAGENT_MODEL=repo/retry-model\n' >"$retry_repo/.workflow-skills/subagents.conf"
printf 'OPENCODE_SUBAGENT_MODEL=global/model\n' >"$conf_file"
: >"$stub_dir/opencode.args"
retry_task="$(cd "$retry_repo" && run_delegate "$oc" start --json "repo model" | jq -r .task_id)"
grep -q -- '--model repo/retry-model' "$stub_dir/opencode.args" \
  || fail "opencode: the repo model was not used: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" wait "$retry_task" --poll-timeout 30 >/dev/null
: >"$stub_dir/opencode.args"
( cd "$stub_dir" && run_delegate "$oc" retry "$retry_task" --reason "from elsewhere" "again" ) >/dev/null
run_delegate "$oc" wait "$retry_task" --poll-timeout 30 >/dev/null
grep -q -- '--model repo/retry-model' "$stub_dir/opencode.args" \
  || fail "opencode: a retry from another directory lost the Task's repo config: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" decide "$retry_task" accept --reason "repo retry fixture" >/dev/null

# A bare retry keeps the Task's model, not the model configured now; an
# explicit --model on the retry replaces it and sticks for later retries.
echo 'OPENCODE_SUBAGENT_MODEL=conf/now' >"$conf_file"
: >"$stub_dir/opencode.args"
inherit_task="$(run_delegate "$oc" start --json --model task/original "model task" | jq -r .task_id)"
grep -q -- '--model task/original' "$stub_dir/opencode.args" \
  || fail "opencode: launch did not use the explicit model: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" wait "$inherit_task" --poll-timeout 30 >/dev/null
: >"$stub_dir/opencode.args"
run_delegate "$oc" retry "$inherit_task" --reason "bare retry one" "again" >/dev/null
run_delegate "$oc" wait "$inherit_task" --poll-timeout 30 >/dev/null
grep -q -- '--model task/original' "$stub_dir/opencode.args" \
  || fail "opencode: bare retry did not keep the Task's model: $(cat "$stub_dir/opencode.args")"
grep -q -- '--model conf/now' "$stub_dir/opencode.args" \
  && fail "opencode: bare retry fell back to the configured model: $(cat "$stub_dir/opencode.args")"
jq -e '.model == "task/original"' "$(taskdir_of "$inherit_task")/task.json" >/dev/null \
  || fail "opencode: bare retry rewrote the Task's model"

# With no configured model at all, a bare retry still runs the Task's model
rm -f "$conf_file"
: >"$stub_dir/opencode.args"
run_delegate "$oc" retry "$inherit_task" --reason "bare retry, no conf" "again" >/dev/null
run_delegate "$oc" wait "$inherit_task" --poll-timeout 30 >/dev/null
grep -q -- '--model task/original' "$stub_dir/opencode.args" \
  || fail "opencode: bare retry without a configured model lost the Task's model: $(cat "$stub_dir/opencode.args")"
echo 'OPENCODE_SUBAGENT_MODEL=conf/now' >"$conf_file"

# --save-default on a retry still requires an explicit --model, never the
# inherited one, and leaves the conf untouched
set +e
msg="$(run_delegate "$oc" retry "$inherit_task" --save-default --reason "no flag" "again" 2>&1)"
code=$?
set -e
[ "$code" -eq 2 ] || fail "opencode: retry --save-default without --model should exit 2, got $code"
grep -q <<<"$msg" -- '--save-default requires --model' || fail "opencode: retry --save-default error unclear: $msg"
grep -qx 'OPENCODE_SUBAGENT_MODEL=conf/now' "$conf_file" \
  || fail "opencode: retry --save-default without --model rewrote the conf: $(cat "$conf_file")"

# An explicit --model on the retry wins, becomes the Task's model, and a
# later bare retry inherits the override, not the original model
: >"$stub_dir/opencode.args"
run_delegate "$oc" retry "$inherit_task" --model task/override --reason "explicit override" "again" >/dev/null
run_delegate "$oc" wait "$inherit_task" --poll-timeout 30 >/dev/null
grep -q -- '--model task/override' "$stub_dir/opencode.args" \
  || fail "opencode: explicit retry --model did not win: $(cat "$stub_dir/opencode.args")"
jq -e '.model == "task/override"' "$(taskdir_of "$inherit_task")/task.json" >/dev/null \
  || fail "opencode: explicit retry --model was not persisted on the Task"
: >"$stub_dir/opencode.args"
run_delegate "$oc" retry "$inherit_task" --reason "bare retry after override" "again" >/dev/null
run_delegate "$oc" wait "$inherit_task" --poll-timeout 30 >/dev/null
grep -q -- '--model task/override' "$stub_dir/opencode.args" \
  || fail "opencode: bare retry after an explicit override did not keep it: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" decide "$inherit_task" accept --reason "model inheritance fixture complete" >/dev/null

# resume by session id lands on the same Task through retry, so it keeps
# that Task's model too instead of the configured one
: >"$stub_dir/opencode.args"
resume_task="$(STUB_SESSION=ses_inherit_model run_delegate "$oc" start --json --model task/resumeorig "resume model task" | jq -r .task_id)"
run_delegate "$oc" wait "$resume_task" --poll-timeout 30 >/dev/null
grep -q -- '--model task/resumeorig' "$stub_dir/opencode.args" \
  || fail "opencode: resume fixture launch did not use the explicit model: $(cat "$stub_dir/opencode.args")"
: >"$stub_dir/opencode.args"
STUB_SESSION=ses_inherit_model run_delegate "$oc" resume ses_inherit_model "again" >/dev/null
run_delegate "$oc" wait "$resume_task" --poll-timeout 30 >/dev/null
grep -q -- '--model task/resumeorig' "$stub_dir/opencode.args" \
  || fail "opencode: resume to an existing Task did not keep its model: $(cat "$stub_dir/opencode.args")"
grep -q -- '--model conf/now' "$stub_dir/opencode.args" \
  && fail "opencode: resume fell back to the configured model: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" decide "$resume_task" accept --reason "resume model fixture complete" >/dev/null

# The same inheritance holds for a researcher Task: a bare retry keeps the
# model recorded on the Task, not the researcher or worker conf model
: >"$stub_dir/opencode.args"
research_task="$(run_delegate "$oc" start --json --role researcher --model task/researchorig "research model task" | jq -r .task_id)"
run_delegate "$oc" wait "$research_task" --poll-timeout 30 >/dev/null
grep -q -- '--agent workflow-researcher --model task/researchorig' "$stub_dir/opencode.args" \
  || fail "opencode: researcher launch did not use the explicit model: $(cat "$stub_dir/opencode.args")"
: >"$stub_dir/opencode.args"
run_delegate "$oc" retry "$research_task" --reason "bare researcher retry" "again" >/dev/null
run_delegate "$oc" wait "$research_task" --poll-timeout 30 >/dev/null
grep -q -- '--agent workflow-researcher --model task/researchorig' "$stub_dir/opencode.args" \
  || fail "opencode: bare researcher retry did not keep the Task's model: $(cat "$stub_dir/opencode.args")"
grep -q -- '--model conf/now' "$stub_dir/opencode.args" \
  && fail "opencode: bare researcher retry fell back to the configured model: $(cat "$stub_dir/opencode.args")"
run_delegate "$oc" decide "$research_task" accept --reason "researcher model fixture complete" >/dev/null

# --- session archiving ------------------------------------------------------
# A finished Task's Session is archived through the API (reversible), never
# deleted. Archiving is best-effort and must never block settling a Task.

api_arg() { grep -Fq "$1" "$stub_dir/opencode-api.args" 2>/dev/null; }

# verify and decide retry leave the Task open: no archive. accept archives the
# Session and its child, and records session_archived events.
: >"$stub_dir/opencode-api.args"
out="$(STUB_SESSION=ses_arch1 run_delegate "$oc" start "archive probe one")"
arch1_task="$(task_of "$out")"
arch1_td="$(taskdir_of "$arch1_task")"
run_delegate "$oc" wait "$arch1_task" --poll-timeout 30 >/dev/null
run_delegate "$oc" verify "$arch1_task" -- true >/dev/null
if api_arg 'patch /api/session/ses_arch1 '; then
  fail "opencode: verify archived a still-open Task's session"
fi
jq -c -n '{id: "ses_arch1_child", title: "child", parentID: "ses_arch1", archived: false}' \
  >>"$stub_dir/sessions/index.jsonl"
run_delegate "$oc" decide "$arch1_task" retry --reason "second look" >/dev/null
if api_arg 'patch /api/session/ses_arch1 '; then
  fail "opencode: decide retry archived a still-open Task's session"
fi
run_delegate "$oc" decide "$arch1_task" accept --reason "looks right" >/dev/null
api_arg 'patch /api/session/ses_arch1 --data {"archived":true}' \
  || fail "opencode: accept did not archive the session: $(cat "$stub_dir/opencode-api.args")"
api_arg 'patch /api/session/ses_arch1_child --data {"archived":true}' \
  || fail "opencode: accept did not archive the child session: $(cat "$stub_dir/opencode-api.args")"
jq -s -e '[.[] | select(.id == "ses_arch1_child")][0].archived == true' "$stub_dir/sessions/index.jsonl" >/dev/null \
  || fail "opencode: child session not marked archived in the index"
grep -q '"type":"session_archived"' "$arch1_td/events.jsonl" \
  || fail "opencode: no session_archived event at accept"

# --keep-session at accept keeps the Session visible and persists the choice
out="$(STUB_SESSION=ses_archkeep run_delegate "$oc" start "archive keep probe")"
archk_task="$(task_of "$out")"
archk_td="$(taskdir_of "$archk_task")"
run_delegate "$oc" wait "$archk_task" --poll-timeout 30 >/dev/null
: >"$stub_dir/opencode-api.args"
run_delegate "$oc" decide "$archk_task" accept --keep-session --reason "keep for audit" >/dev/null
jq -e '.keep_session == true and .state == "accepted"' "$archk_td/task.json" >/dev/null \
  || fail "opencode: --keep-session at accept was not persisted on a closed Task"
if api_arg 'patch /api/session/ses_archkeep '; then
  fail "opencode: --keep-session session archived at accept"
fi

# plain cancel archives; cancel --keep-task does not (the Task stays open)
out="$(STUB_SLEEP=30 STUB_SESSION=ses_archct run_delegate "$oc" start "archive cancel probe")"
archct_task="$(task_of "$out")"
archct_td="$(taskdir_of "$archct_task")"
sleep 2
: >"$stub_dir/opencode-api.args"
set +e
run_delegate "$oc" cancel "$archct_task" --keep-task --reason "stalled" >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 130 ] || fail "opencode: cancel --keep-task should exit 130, got $code"
jq -e '.state == "awaiting_supervisor"' "$archct_td/task.json" >/dev/null \
  || fail "opencode: cancel --keep-task closed the Task"
if api_arg 'patch /api/session/ses_archct '; then
  fail "opencode: cancel --keep-task archived a still-open Task's session"
fi
set +e
run_delegate "$oc" cancel "$archct_task" >/dev/null 2>&1
code=$?
set -e
[ "$code" -eq 130 ] || fail "opencode: plain cancel should exit 130, got $code"
jq -e '.state == "cancelled"' "$archct_td/task.json" >/dev/null \
  || fail "opencode: plain cancel did not close the Task"
api_arg 'patch /api/session/ses_archct --data {"archived":true}' \
  || fail "opencode: plain cancel did not archive the session: $(cat "$stub_dir/opencode-api.args")"

# retry --new-session archives the superseded Session at supersede time
out="$(STUB_SESSION=ses_archold run_delegate "$oc" start "archive supersede probe")"
arch4_task="$(task_of "$out")"
run_delegate "$oc" wait "$arch4_task" --poll-timeout 30 >/dev/null
: >"$stub_dir/opencode-api.args"
STUB_SESSION=ses_archnew run_delegate "$oc" retry "$arch4_task" --new-session --reason "session is stuck" "retry in a fresh session" >/dev/null
run_delegate "$oc" wait "$arch4_task" --poll-timeout 30 >/dev/null
api_arg 'patch /api/session/ses_archold --data {"archived":true}' \
  || fail "opencode: --new-session retry did not archive the superseded session: $(cat "$stub_dir/opencode-api.args")"
if api_arg 'patch /api/session/ses_archnew '; then
  fail "opencode: fresh retry session archived at launch"
fi
arch4_td="$(taskdir_of "$arch4_task")"
jq -e '.session_id == "ses_archnew"' "$arch4_td/task.json" >/dev/null \
  || fail "opencode: --new-session retry did not move the Task to the new session"

# resuming an archived Session under a new Task unarchives it; that Task's
# settle re-archives it
: >"$stub_dir/opencode-api.args"
out="$(run_delegate "$oc" resume ses_archold "adopted correction")"
arch5_task="$(task_of "$out")"
api_arg 'patch /api/session/ses_archold --data {"archived":false}' \
  || fail "opencode: adopting an archived session did not unarchive it: $(cat "$stub_dir/opencode-api.args")"
jq -s -e '[.[] | select(.id == "ses_archold")][0].archived == false' "$stub_dir/sessions/index.jsonl" >/dev/null \
  || fail "opencode: adopted session still marked archived in the index"
run_delegate "$oc" wait "$arch5_task" --poll-timeout 30 >/dev/null
: >"$stub_dir/opencode-api.args"
run_delegate "$oc" decide "$arch5_task" accept --reason "adopted run done" >/dev/null
api_arg 'patch /api/session/ses_archold --data {"archived":true}' \
  || fail "opencode: adopted session not re-archived at settle: $(cat "$stub_dir/opencode-api.args")"

# an explicit retry --resume of a different archived Session unarchives that
# Session's root only; its children stay archived
: >"$stub_dir/opencode-api.args"
run_delegate "$oc" retry "$arch4_task" --resume ses_arch1 --reason "reopen the first session" "continue in ses_arch1" >/dev/null
run_delegate "$oc" wait "$arch4_task" --poll-timeout 30 >/dev/null
api_arg 'patch /api/session/ses_arch1 --data {"archived":false}' \
  || fail "opencode: explicit retry --resume did not unarchive the session: $(cat "$stub_dir/opencode-api.args")"
jq -s -e '[.[] | select(.id == "ses_arch1_child")][0].archived == true' "$stub_dir/sessions/index.jsonl" >/dev/null \
  || fail "opencode: adoption unarchived child sessions too (root-only expected)"
jq -e '.session_id == "ses_arch1"' "$arch4_td/task.json" >/dev/null \
  || fail "opencode: retry --resume did not move the Task to the resumed session"

# the explicit archive sweep: --dry-run patches nothing and lists finished and
# superseded Sessions; the real run patches them, respects --keep-session, and
# is idempotent
out="$(STUB_SESSION=ses_archsweep run_delegate "$oc" start "archive sweep probe")"
arch7_task="$(task_of "$out")"
arch7_td="$(taskdir_of "$arch7_task")"
run_delegate "$oc" wait "$arch7_task" --poll-timeout 30 >/dev/null
jq '.state = "accepted"' "$arch7_td/task.json" >"$arch7_td/task.json.tmp"
mv "$arch7_td/task.json.tmp" "$arch7_td/task.json"
: >"$stub_dir/opencode-api.args"
sweep_out="$(run_delegate "$oc" archive --dry-run)"
grep -q "WOULD ARCHIVE: $arch7_task session ses_archsweep" <<<"$sweep_out" \
  || fail "opencode: archive --dry-run missed a finished Task's session: $sweep_out"
grep -q "WOULD ARCHIVE: $arch4_task session ses_archnew" <<<"$sweep_out" \
  || fail "opencode: archive --dry-run missed a superseded session: $sweep_out"
if grep -q 'ses_archkeep' <<<"$sweep_out"; then
  fail "opencode: archive sweep listed a --keep-session session: $sweep_out"
fi
if grep -q "WOULD ARCHIVE: $arch1_task session ses_arch1" <<<"$sweep_out"; then
  fail "opencode: archive sweep listed a session in use by an open Task: $sweep_out"
fi
if api_arg 'patch /api/session/'; then
  fail "opencode: archive --dry-run patched a session"
fi
sweep_out="$(run_delegate "$oc" archive 2>/dev/null)"
grep -qE 'archived [0-9]+ session\(s\); [0-9]+ failed;' <<<"$sweep_out" \
  || fail "opencode: archive sweep summary missing counts: $sweep_out"
api_arg 'patch /api/session/ses_archsweep --data {"archived":true}' \
  || fail "opencode: archive sweep did not patch a finished Task's session: $(cat "$stub_dir/opencode-api.args")"
if api_arg 'patch /api/session/ses_archkeep '; then
  fail "opencode: archive sweep patched a --keep-session session"
fi
if api_arg 'patch /api/session/ses_arch1 --data {"archived":true}'; then
  fail "opencode: archive sweep re-archived a session in use by an open Task"
fi
if api_arg 'patch /api/session/ses_arch1_child --data {"archived":true}'; then
  fail "opencode: archive sweep patched descendants of an in-use session"
fi
sweep_archold_patches="$(grep -Fc 'patch /api/session/ses_archold --data {"archived":true}' "$stub_dir/opencode-api.args")"
[ "$sweep_archold_patches" -eq 1 ] \
  || fail "opencode: archive sweep patched a cross-Task shared session $sweep_archold_patches time(s), expected exactly 1"
run_delegate "$oc" archive >/dev/null
run_delegate "$oc" archive --dry-run --json \
  | jq -e '.dry_run == true and (.roots | type == "array") and (.would_archive >= 1)
           and ([.roots[] | select(.session_id == "ses_archsweep")] | length == 1)' >/dev/null \
  || fail "opencode: archive --dry-run --json shape wrong"

# archive failure is best-effort: decide still succeeds, warns, records the
# failure event, and the sweep retries the patch later
out="$(STUB_SESSION=ses_archfail run_delegate "$oc" start "archive failure probe")"
arch8_task="$(task_of "$out")"
arch8_td="$(taskdir_of "$arch8_task")"
run_delegate "$oc" wait "$arch8_task" --poll-timeout 30 >/dev/null
set +e
msg="$(STUB_API_FAIL=1 run_delegate "$oc" decide "$arch8_task" accept --reason "done anyway" 2>&1)"
code=$?
set -e
[ "$code" -eq 0 ] || fail "opencode: archive failure blocked decide accept (exit $code): $msg"
jq -e '.state == "accepted"' "$arch8_td/task.json" >/dev/null \
  || fail "opencode: archive failure left the Task unsettled"
grep -q 'WARN: could not archive session ses_archfail' <<<"$msg" \
  || fail "opencode: archive failure not warned: $msg"
grep -q '"type":"session_archive_failed"' "$arch8_td/events.jsonl" \
  || fail "opencode: no session_archive_failed event"
grep -q '"reason":"child_listing_failed"' "$arch8_td/events.jsonl" \
  || fail "opencode: child-listing failure not surfaced as an event"
: >"$stub_dir/opencode-api.args"
run_delegate "$oc" archive >/dev/null
api_arg 'patch /api/session/ses_archfail --data {"archived":true}' \
  || fail "opencode: archive sweep did not retry a failed archive: $(cat "$stub_dir/opencode-api.args")"

rm -f "$conf_file"

# --- linked Sessions ----------------------------------------------------------
# Inside an OpenCode-hosted chat the Task's Session is a child of the caller
# on the background service; elsewhere it runs standalone and says why.
last_event() { jq -c --arg t "$2" 'select(.type == $t)' "$1/events.jsonl" | tail -1; }

# Config: default auto, global off, repo off over global auto, repo unset.
cfg="$(run_delegate "$oc" config --json)"
jq -e '.OPENCODE_SUBAGENT_LINK == {value: "auto", source: "default"}' <<<"$cfg" >/dev/null \
  || fail "opencode: link default not auto: $cfg"
printf 'OPENCODE_SUBAGENT_LINK=off\n' >"$conf_file"
cfg="$(run_delegate "$oc" config --json)"
jq -e --arg f "$conf_file" '.OPENCODE_SUBAGENT_LINK == {value: "off", source: $f}' <<<"$cfg" >/dev/null \
  || fail "opencode: global link=off not shown with its source: $cfg"
link_repo="$stub_dir/link-repo"
mkdir -p "$link_repo/.workflow-skills"
git -C "$link_repo" init -q
printf 'OPENCODE_SUBAGENT_LINK=auto\n' >"$conf_file"
printf 'OPENCODE_SUBAGENT_LINK=off\n' >"$link_repo/.workflow-skills/subagents.conf"
cfg="$(run_delegate "$oc" config --json --cwd "$link_repo")"
jq -e '.OPENCODE_SUBAGENT_LINK.value == "off" and (.OPENCODE_SUBAGENT_LINK.source | endswith(".workflow-skills/subagents.conf"))' <<<"$cfg" >/dev/null \
  || fail "opencode: repo link=off did not override global auto: $cfg"
jq -e '.warnings == []' <<<"$cfg" >/dev/null || fail "opencode: repo link key warned: $cfg"
# Repo off really disables linking, even with a known parent.
: >"$stub_dir/opencode-api.args"
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_repooff \
  run_delegate "$oc" start --json --model t/m --cwd "$link_repo" "repo off task")"
td="$(taskdir_of "$(jq -r .task_id <<<"$out")")"
run_delegate "$oc" wait "$(jq -r .task_id <<<"$out")" --poll-timeout 30 >/dev/null
api_arg 'session.create' && fail "opencode: link=off still created a linked session"
jq -e '.link == "standalone" and .link_fallback_reason == null and .server == "standalone"' "$td/task.json" >/dev/null \
  || fail "opencode: link=off Task record wrong: $(cat "$td/task.json")"
[ -z "$(last_event "$td" link_fallback)" ] || fail "opencode: link=off recorded a fallback"
run_delegate "$oc" config --repo unset OPENCODE_SUBAGENT_LINK --cwd "$link_repo" >/dev/null
cfg="$(run_delegate "$oc" config --json --cwd "$link_repo")"
jq -e '.OPENCODE_SUBAGENT_LINK.value == "auto"' <<<"$cfg" >/dev/null \
  || fail "opencode: config --repo unset did not remove the link key: $cfg"
rm -f "$conf_file"

# Fallbacks: no parent env, and a parent the service does not know.
out="$(STUB_SESSION=ses_noenv run_delegate "$oc" start --json --model t/m "no parent env")"
td="$(taskdir_of "$(jq -r .task_id <<<"$out")")"
err="$(run_delegate "$oc" wait "$(jq -r .task_id <<<"$out")" --poll-timeout 30 2>&1 >/dev/null)"
grep -q 'subagent notification' <<<"$err" && fail "opencode: standalone wait printed the linked notice: $err"
jq -e '.link == "standalone" and .link_fallback_reason == "no_parent_env" and .parent_session_id == null' "$td/task.json" >/dev/null \
  || fail "opencode: no_parent_env fallback not recorded: $(cat "$td/task.json")"
last_event "$td" link_fallback | grep -q '"reason":"no_parent_env"' || fail "opencode: no link_fallback event"
grep -q -- 'run --standalone --format json' "$stub_dir/opencode.args" || fail "opencode: standalone argv changed"
out="$(TEST_OPENCODE_SESSION_ID=ses_ghost STUB_SESSION=ses_ghostchild run_delegate "$oc" start --json --model t/m "ghost parent")"
td="$(taskdir_of "$(jq -r .task_id <<<"$out")")"
run_delegate "$oc" wait "$(jq -r .task_id <<<"$out")" --poll-timeout 30 >/dev/null
jq -e '.link_fallback_reason == "parent_not_found" and .server == "standalone"' "$td/task.json" >/dev/null \
  || fail "opencode: parent_not_found fallback not recorded: $(cat "$td/task.json")"
run_delegate "$oc" decide "$(jq -r .task_id <<<"$out")" accept --reason "fallback fixture" >/dev/null
api_arg 'patch /api/session/ses_ghostchild ' || fail "opencode: standalone Task stopped archiving"

# Linked launch: one create with the full payload, move into the tree, run on
# the service with --session and no --standalone.
: >"$stub_dir/opencode-create.jsonl"
: >"$stub_dir/opencode.args"
: >"$stub_dir/opencode-api.args"
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_child \
  run_delegate "$oc" run --json --model prov/mod-1 "linked task" 2>"$stub_dir/link-run.err")"
link_task="$(jq -r .task_id <<<"$out")"
[ "$(grep -c 'also delivered to the chat as a subagent notification' "$stub_dir/link-run.err")" -eq 1 ] \
  || fail "opencode: linked run lacks one notification notice: $(cat "$stub_dir/link-run.err")"
err="$(run_delegate "$oc" wait "$link_task" --poll-timeout 5 2>&1 >/dev/null)"
grep -q "NOTE: $link_task is linked" <<<"$err" || fail "opencode: linked wait lacks the notice: $err"
err="$(run_delegate "$oc" wait --any "$link_task" --poll-timeout 5 2>&1 >/dev/null)"
grep -q "NOTE: $link_task is linked" <<<"$err" || fail "opencode: linked wait --any lacks the notice: $err"
td="$(taskdir_of "$link_task")"
jq -e '.link == "linked" and .parent_session_id == "ses_parent" and .session_id == "ses_child"' <<<"$out" >/dev/null \
  || fail "opencode: --json flat view lacks link fields: $out"
[ "$(wc -l <"$stub_dir/opencode-create.jsonl")" -eq 1 ] || fail "opencode: expected one session.create"
jq -e --arg t "$link_task" '.parentID == "ses_parent" and .permissions == [] and .agent == "workflow-worker"
    and .model == {providerID: "prov", id: "mod-1"} and .title == "workflow-worker \($t)/attempt_001"
    and .metadata.workflow_skills.task_id == $t' "$stub_dir/opencode-create.jsonl" >/dev/null \
  || fail "opencode: linked create payload wrong: $(cat "$stub_dir/opencode-create.jsonl")"
jq -e '.link == "linked" and .server == "service" and .parent_session_id == "ses_parent" and .link_fallback_reason == null
    and .server_url == "http://stub.host:4096"' "$td/task.json" >/dev/null \
  || fail "opencode: linked Task record wrong: $(cat "$td/task.json")"
# The host server, not the background service, creates, moves and runs the child.
for call in 'api session.create' 'api session.move' 'run --format'; do
  grep -qx "$call http://stub.host:4096" "$stub_dir/opencode-server.log" \
    || fail "opencode: linked '$call' not sent to the host server: $(cat "$stub_dir/opencode-server.log")"
done
last_event "$td" session_linked | grep -q '"session_id":"ses_child"' || fail "opencode: no session_linked event"
last_event "$td" session_moved | grep -q '"ok":true' || fail "opencode: no session_moved event"
grep -n 'session.move' "$stub_dir/opencode-api.args" | grep -q 'sessionID=ses_child' || fail "opencode: linked session not moved"
grep -q -- '--session ses_child' "$stub_dir/opencode.args" || fail "opencode: linked run lacks --session: $(cat "$stub_dir/opencode.args")"
grep -q -- '--standalone' "$stub_dir/opencode.args" && fail "opencode: linked run used --standalone"
jq -e '.outcome.worker == "done"' "$td/task.json" >/dev/null || fail "opencode: linked Task did not finish: $(cat "$td/task.json")"
run_delegate "$oc" show "$link_task" | grep -q '^LINK: linked parent=ses_parent' || fail "opencode: show lacks LINK line"

# A linked Session is never archived: not at decide, not on --new-session, not by the sweep.
STUB_SESSION=ses_child2 TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  run_delegate "$oc" retry "$link_task" --new-session --reason "fresh child" "again" >/dev/null
run_delegate "$oc" wait "$link_task" --poll-timeout 30 >/dev/null
[ "$(wc -l <"$stub_dir/opencode-create.jsonl")" -eq 2 ] || fail "opencode: --new-session did not create a new linked child"
tail -1 "$stub_dir/opencode-create.jsonl" | jq -e '.parentID == "ses_parent" and .permissions == []' >/dev/null \
  || fail "opencode: --new-session child payload wrong"
jq -e '.session_id == "ses_child2"' "$td/task.json" >/dev/null || fail "opencode: --new-session id not recorded"

# Same-Session retry and resume continue the linked child: no session.create, no --standalone.
: >"$stub_dir/opencode.args"
TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  run_delegate "$oc" retry "$link_task" --reason "same child" "again" >/dev/null
run_delegate "$oc" wait "$link_task" --poll-timeout 30 >/dev/null
TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  run_delegate "$oc" resume ses_child2 --reason "resume child" "again" >/dev/null
run_delegate "$oc" wait "$link_task" --poll-timeout 30 >/dev/null
[ "$(wc -l <"$stub_dir/opencode-create.jsonl")" -eq 2 ] || fail "opencode: same-Session retry created a session"
[ "$(grep -c -- '--session ses_child2' "$stub_dir/opencode.args")" -eq 2 ] \
  || fail "opencode: same-Session retry/resume did not continue the child: $(cat "$stub_dir/opencode.args")"
grep -q -- '--standalone' "$stub_dir/opencode.args" && fail "opencode: linked retry used --standalone"
jq -e '.link == "linked" and .parent_session_id == "ses_parent"' "$td/task.json" >/dev/null \
  || fail "opencode: same-Session retry changed the link: $(cat "$td/task.json")"

# Parent gone: the new Session nests under the current caller.
STUB_SESSION=ses_child3 TEST_OPENCODE_SESSION_ID=ses_parent2 STUB_PARENTS=ses_parent2 \
  run_delegate "$oc" retry "$link_task" --new-session --reason "parent gone" "again" >/dev/null
run_delegate "$oc" wait "$link_task" --poll-timeout 30 >/dev/null
tail -1 "$stub_dir/opencode-create.jsonl" | jq -e '.parentID == "ses_parent2" and .permissions == []' >/dev/null \
  || fail "opencode: parent-gone retry did not link to the caller: $(tail -1 "$stub_dir/opencode-create.jsonl")"
jq -e '.link == "linked" and .parent_session_id == "ses_parent2" and .session_id == "ses_child3"' "$td/task.json" >/dev/null \
  || fail "opencode: parent-gone relink not recorded: $(cat "$td/task.json")"
last_event "$td" link_parent_gone | grep -q '"new_parent_session_id":"ses_parent2"' || fail "opencode: no link_parent_gone event"
grep -n 'session.move' "$stub_dir/opencode-api.args" | grep -q 'sessionID=ses_child3' || fail "opencode: relinked child not moved"

# Parent gone and no linkable caller: standalone, link_fallback recorded, no create.
STUB_SESSION=ses_solo run_delegate "$oc" retry "$link_task" --new-session --reason "no parent" "again" >/dev/null
run_delegate "$oc" wait "$link_task" --poll-timeout 30 >/dev/null
[ "$(wc -l <"$stub_dir/opencode-create.jsonl")" -eq 3 ] || fail "opencode: standalone fallback created a linked session"
jq -e '.link == "standalone" and .server == "standalone" and .link_fallback_reason == "parent_not_found" and .session_id == "ses_solo"' "$td/task.json" >/dev/null \
  || fail "opencode: parent-gone standalone fallback wrong: $(cat "$td/task.json")"
last_event "$td" link_fallback | grep -q '"reason":"parent_not_found"' || fail "opencode: no link_fallback on parent-gone retry"
api_arg 'patch /api/session/ses_child3' && fail "opencode: superseded linked session archived"
[ -s "$stub_dir/invariant-violations" ] && fail "opencode: --standalone touched a linked session: $(cat "$stub_dir/invariant-violations")"
run_delegate "$oc" decide "$link_task" accept --reason "linked fixture" >/dev/null
run_delegate "$oc" archive >/dev/null
api_arg 'patch /api/session/ses_child' && fail "opencode: a linked session was archived: $(cat "$stub_dir/opencode-api.args")"
[ "$(jq -c 'select(.type == "session_archive_skipped")' "$td/events.jsonl" | wc -l)" -ge 3 ] \
  || fail "opencode: linked archive skips not recorded: $(cat "$td/events.jsonl")"

# Researcher role: same payload contract, its own agent, permissions still [].
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_rchild \
  run_delegate "$oc" run --json --model t/m --role researcher "linked research")"
tail -1 "$stub_dir/opencode-create.jsonl" | jq -e '.agent == "workflow-researcher" and .permissions == []' >/dev/null \
  || fail "opencode: researcher create payload wrong: $(tail -1 "$stub_dir/opencode-create.jsonl")"
run_delegate "$oc" decide "$(jq -r .task_id <<<"$out")" accept --reason "research fixture" >/dev/null

# Move mismatch: infrastructure failure, no worker, the child archived on the service.
: >"$stub_dir/opencode.args"
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_stray STUB_MOVE_FAIL=1 \
  run_delegate "$oc" start --json --model t/m "stray child")"
td="$(taskdir_of "$(jq -r .task_id <<<"$out")")"
jq -e '.failure_class == "session_move_failed" and .recommended_action == "repair_infrastructure"' "$td/task.json" >/dev/null \
  || fail "opencode: move mismatch not an infrastructure failure: $(cat "$td/task.json")"
[ ! -s "$stub_dir/opencode.args" ] || fail "opencode: a worker launched after a failed move: $(cat "$stub_dir/opencode.args")"
grep -q '^api 0 api patch /api/session/ses_stray' "$stub_dir/opencode-standalone.log" \
  || fail "opencode: stray child not archived through the service"
last_event "$td" session_moved | grep -q '"ok":false' || fail "opencode: failed move not recorded"

# Create failure falls back to standalone.
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_cf STUB_CREATE_FAIL=1 \
  run_delegate "$oc" run --json --model t/m "create fails")"
jq -e '.link == "standalone"' <<<"$out" >/dev/null || fail "opencode: create failure did not fall back"
jq -e '.link_fallback_reason == "create_failed"' "$(taskdir_of "$(jq -r .task_id <<<"$out")")/task.json" >/dev/null \
  || fail "opencode: create_failed not recorded"

# Fallback reasons the service and the CLI cause.
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_down STUB_SERVICE_DOWN=1 \
  run_delegate "$oc" run --json --model t/m "service down")"
jq -e '.link_fallback_reason == "service_unreachable" and .server == "standalone"' "$(taskdir_of "$(jq -r .task_id <<<"$out")")/task.json" >/dev/null \
  || fail "opencode: service_unreachable not recorded"
: >"$stub_dir/opencode-create.jsonl"
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_old STUB_VERSION=2.3.9 \
  run_delegate "$oc" run --json --model t/m "old cli link")"
jq -e '.link_fallback_reason == "unsupported_opencode"' "$(taskdir_of "$(jq -r .task_id <<<"$out")")/task.json" >/dev/null \
  || fail "opencode: unsupported_opencode not recorded"
[ ! -s "$stub_dir/opencode-create.jsonl" ] || fail "opencode: created a linked session on OpenCode 2.3"

# --link: a usage error naming the reason whenever nothing is linkable; no Task is left behind.
ntasks() { find "$stub_dir/state/workflow-skills/subagents" -maxdepth 1 -name 'task_*' | wc -l; }
for case_ in "no_parent_env|" "parent_not_found|TEST_OPENCODE_SESSION_ID=ses_ghost" \
  "service_unreachable|TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SERVICE_DOWN=1" \
  "unsupported_opencode|TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_VERSION=2.3.9"; do
  want="${case_%%|*}"; before="$(ntasks)"
  set +e
  msg="$( eval "${case_#*|} run_delegate \"\$oc\" start --link --model t/m forced" 2>&1)"; code=$?
  set -e
  [ "$code" -eq 2 ] || fail "opencode: --link ($want) should exit 2, got $code: $msg"
  grep -q "cannot be linked: $want" <<<"$msg" || fail "opencode: --link error lacks $want: $msg"
  [ "$(ntasks)" -eq "$before" ] || fail "opencode: --link ($want) left a Task behind"
done

# --link beats a key set to off; --no-link beats auto with a live parent.
printf 'OPENCODE_SUBAGENT_LINK=off\n' >"$conf_file"
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_forced \
  run_delegate "$oc" run --json --link --model t/m "forced link")"
jq -e '.link == "linked" and .parent_session_id == "ses_parent"' <<<"$out" >/dev/null || fail "opencode: --link did not override off: $out"
rm -f "$conf_file"
: >"$stub_dir/opencode-create.jsonl"
out="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_nolink \
  run_delegate "$oc" run --json --no-link --model t/m "no link")"
nl_task="$(jq -r .task_id <<<"$out")"
jq -e '.link == "standalone" and .link_fallback_reason == null' "$(taskdir_of "$nl_task")/task.json" >/dev/null \
  || fail "opencode: --no-link Task record wrong"
[ ! -s "$stub_dir/opencode-create.jsonl" ] || fail "opencode: --no-link created a linked session"
set +e; msg="$(run_delegate "$oc" start --link --resume ses_nolink --model t/m "x" 2>&1)"; code=$?; set -e
[ "$code" -eq 2 ] || fail "opencode: --link with --resume should exit 2, got $code"

# Retry: the flags need --new-session; --link turns a standalone Task into a linked one.
set +e; msg="$(run_delegate "$oc" retry "$nl_task" --link --reason r "again" 2>&1)"; code=$?; set -e
[ "$code" -eq 2 ] && grep -q 'need --new-session' <<<"$msg" || fail "opencode: retry --link without --new-session: $code $msg"
TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_relinked \
  run_delegate "$oc" retry "$nl_task" --new-session --link --reason "link it" "again" >/dev/null
run_delegate "$oc" wait "$nl_task" --poll-timeout 30 >/dev/null
jq -e '.link == "linked" and .server == "service" and .session_id == "ses_relinked"' "$(taskdir_of "$nl_task")/task.json" >/dev/null \
  || fail "opencode: retry --link did not link: $(cat "$(taskdir_of "$nl_task")/task.json")"
grep -q '^api 1 api --standalone patch /api/session/ses_nolink' "$stub_dir/opencode-standalone.log" \
  || fail "opencode: superseded standalone Session not archived through --standalone: $(grep ses_nolink "$stub_dir/opencode-standalone.log")"
# --no-link on the linked Task: a standalone Session, the linked one left alone.
STUB_SESSION=ses_unlinked run_delegate "$oc" retry "$nl_task" --new-session --no-link --reason "unlink" "again" >/dev/null
run_delegate "$oc" wait "$nl_task" --poll-timeout 30 >/dev/null
jq -e '.link == "standalone" and .server == "standalone"' "$(taskdir_of "$nl_task")/task.json" >/dev/null \
  || fail "opencode: retry --no-link did not unlink"
api_arg 'patch /api/session/ses_relinked' && fail "opencode: retry --no-link archived the linked Session"
run_delegate "$oc" decide "$nl_task" accept --reason "flags fixture" >/dev/null

# link-status: what a launch here would do, and why.
ls_="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent run_delegate "$oc" link-status --json)"
jq -e '.would_link == true and .reason == null and .service == "reachable" and .parent_env == true
    and .opencode_version == "2.4.6" and .value == "auto" and .source == "default"' <<<"$ls_" >/dev/null \
  || fail "opencode: link-status (linkable) wrong: $ls_"
ls_="$(run_delegate "$oc" link-status --json)"
jq -e '.would_link == false and .reason == "no_parent_env" and .service == "not_checked" and .parent_env == false' <<<"$ls_" >/dev/null \
  || fail "opencode: link-status (no env) wrong: $ls_"
ls_="$(TEST_OPENCODE_SESSION_ID=ses_ghost run_delegate "$oc" link-status --json)"
jq -e '.reason == "parent_not_found"' <<<"$ls_" >/dev/null || fail "opencode: link-status (ghost) wrong: $ls_"
ls_="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_SERVICE_DOWN=1 run_delegate "$oc" link-status --json)"
jq -e '.reason == "service_unreachable" and .service == "unreachable"' <<<"$ls_" >/dev/null || fail "opencode: link-status (down) wrong: $ls_"
ls_="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_VERSION=2.3.9 run_delegate "$oc" link-status --json)"
jq -e '.reason == "unsupported_opencode" and .version_ok == false' <<<"$ls_" >/dev/null || fail "opencode: link-status (old) wrong: $ls_"
ls_="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent run_delegate "$oc" link-status --json --no-link)"
jq -e '.would_link == false and .reason == "off" and .flag == "off"' <<<"$ls_" >/dev/null || fail "opencode: link-status --no-link wrong: $ls_"
ls_="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent run_delegate "$oc" link-status)"
grep -q '^link: linked' <<<"$ls_" || fail "opencode: link-status text lacks verdict: $ls_"

# Host discovery: without OPENCODE_SUBAGENT_SERVER the host is the nearest
# ancestor listening on a port whose server knows the parent. Every OpenCode
# server shares one database, so the background service also knows the parent,
# but only the host wakes it and shows the child live.
: >"$stub_dir/opencode-server.log"
out="$(TEST_OPENCODE_SUBAGENT_SERVER= STUB_LISTEN_PID=$$ TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  STUB_SESSION=ses_found run_delegate "$oc" run --json --model t/m "discovered host")"
td="$(taskdir_of "$(jq -r .task_id <<<"$out")")"
jq -e '.link == "linked" and .server_url == "http://127.0.0.1:4242"' "$td/task.json" >/dev/null \
  || fail "opencode: discovered host not recorded: $(cat "$td/task.json")"
grep -qx 'run --format http://127.0.0.1:4242' "$stub_dir/opencode-server.log" \
  || fail "opencode: linked run not sent to the discovered host: $(cat "$stub_dir/opencode-server.log")"
ls_="$(TEST_OPENCODE_SUBAGENT_SERVER= STUB_LISTEN_PID=$$ TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  run_delegate "$oc" link-status --json)"
jq -e '.would_link == true and .server == "http://127.0.0.1:4242"' <<<"$ls_" >/dev/null \
  || fail "opencode: link-status lacks the discovered host: $ls_"
# No listening ancestor: standalone, host_not_found, nothing created.
: >"$stub_dir/opencode-create.jsonl"
out="$(TEST_OPENCODE_SUBAGENT_SERVER= TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  STUB_SESSION=ses_nohost run_delegate "$oc" run --json --model t/m "no host")"
jq -e '.link_fallback_reason == "host_not_found" and .server == "standalone" and .server_url == null' \
  "$(taskdir_of "$(jq -r .task_id <<<"$out")")/task.json" >/dev/null \
  || fail "opencode: host_not_found not recorded: $(cat "$(taskdir_of "$(jq -r .task_id <<<"$out")")/task.json")"
[ ! -s "$stub_dir/opencode-create.jsonl" ] || fail "opencode: created a linked session with no host server"
# The host's own version gates linking, not the CLI's (a 2.1 service under a 2.5 CLI).
out="$(STUB_SERVER_VERSION=2.1.1 TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent \
  STUB_SESSION=ses_oldhost run_delegate "$oc" run --json --model t/m "old host")"
jq -e '.link_fallback_reason == "unsupported_opencode"' "$(taskdir_of "$(jq -r .task_id <<<"$out")")/task.json" >/dev/null \
  || fail "opencode: an old host server was linked"
[ ! -s "$stub_dir/opencode-create.jsonl" ] || fail "opencode: created a linked session on a 2.1 host"
ls_="$(STUB_SERVER_VERSION=2.1.1 TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent run_delegate "$oc" link-status --json)"
jq -e '.reason == "unsupported_opencode" and .server_version == "2.1.1" and .version_ok == false' <<<"$ls_" >/dev/null \
  || fail "opencode: link-status hides the old host version: $ls_"

# --- stopping linked workers (#30) -------------------------------------------
# linked_start SESSION [ENV...] -> task id of a long-running linked Task.
linked_start() {
  TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION="$1" STUB_SLEEP=30 \
    run_delegate "$oc" start --json --model t/m "linked stop $1" | jq -r .task_id
}
for mode in true false; do
  t="$(linked_start "ses_stop_$mode")"; td="$(taskdir_of "$t")"
  set +e; STUB_INTERRUPT="$mode" run_delegate "$oc" cancel "$t" >/dev/null 2>&1; rc=$?; set -e
  [ "$rc" -eq 130 ] || fail "opencode: linked cancel ($mode) exit $rc"
  last_event "$td" session_interrupted | jq -e --argjson i "$mode" --arg s "ses_stop_$mode" \
    '.interrupted == $i and .reason == "cancel" and .session_id == $s' >/dev/null \
    || fail "opencode: linked cancel ($mode) lacks session_interrupted: $(cat "$td/events.jsonl")"
done
t="$(linked_start ses_stop_fail)"; td="$(taskdir_of "$t")"
set +e; err="$(STUB_INTERRUPT=fail run_delegate "$oc" cancel "$t" 2>&1 >/dev/null)"; rc=$?; set -e
[ "$rc" -eq 130 ] || fail "opencode: failed interrupt changed cancel's exit: $rc"
grep -q 'WARNING: could not interrupt linked session ses_stop_fail' <<<"$err" || fail "opencode: interrupt failure did not warn: $err"
last_event "$td" session_interrupt_failed | grep -q '"reason":"cancel"' || fail "opencode: no session_interrupt_failed event"
jq -e '.state == "cancelled"' "$td/task.json" >/dev/null || fail "opencode: failed interrupt did not cancel"
# Standalone stops never call it.
: >"$stub_dir/opencode-api.args"
out="$(STUB_SLEEP=30 run_delegate "$oc" start --json --no-link --model t/m "standalone stop")"
t="$(jq -r .task_id <<<"$out")"
run_delegate "$oc" cancel "$t" >/dev/null 2>&1 || true
api_arg 'session.interrupt' && fail "opencode: standalone cancel called session.interrupt"
# The hard timeout interrupts a linked Session.
t="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_stop_to STUB_SLEEP=30 \
  run_delegate "$oc" start --json --timeout 1 --model t/m "linked timeout" | jq -r .task_id)"
run_delegate "$oc" wait "$t" --poll-timeout 30 >/dev/null 2>&1 || true
last_event "$(taskdir_of "$t")" session_interrupted | grep -q '"reason":"timeout"' \
  || fail "opencode: linked timeout did not interrupt: $(cat "$(taskdir_of "$t")/events.jsonl")"
# The service dying mid-Attempt ends it promptly as infrastructure.
t="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION=ses_svc STUB_SLEEP=30 \
  run_delegate "$oc" start --json --model t/m "service dies" | jq -r .task_id)"
td="$(taskdir_of "$t")"
sleep 1; touch "$stub_dir/service-down"; s0=$SECONDS
run_delegate "$oc" wait "$t" --poll-timeout 25 >/dev/null 2>&1 || true
rm -f "$stub_dir/service-down"
[ $((SECONDS - s0)) -lt 20 ] || fail "opencode: service loss was not noticed promptly"
jq -e '.failure_class == "service_unavailable" and .recommended_action == "retry_new_session"' "$td/task.json" >/dev/null \
  || fail "opencode: service loss not classified as infrastructure: $(cat "$td/task.json")"
last_event "$td" service_lost | grep -q '"session_id":"ses_svc"' || fail "opencode: no service_lost event"
# recover: a dead runner with the service gone is infrastructure; with it alive,
# the Session is interrupted.
for svc in down up; do
  t="$(TEST_OPENCODE_SESSION_ID=ses_parent STUB_PARENTS=ses_parent STUB_SESSION="ses_rec_$svc" STUB_SLEEP=30 \
    run_delegate "$oc" start --json --model t/m "recover $svc" | jq -r .task_id)"
  td="$(taskdir_of "$t")"; ad="$td/attempts/attempt_001"
  for _ in $(seq 50); do [ -s "$ad/provider.pid" ] && break; sleep 0.1; done
  kill -9 "$(cat "$ad/pid")" 2>/dev/null || true
  pp="$(cat "$ad/provider.pid")"; kill -9 -- "-$pp" 2>/dev/null || kill -9 "$pp" 2>/dev/null || true
  sleep 0.3
  [ "$svc" = up ] || touch "$stub_dir/service-down"
  run_delegate "$oc" recover >/dev/null
  rm -f "$stub_dir/service-down"
  if [ "$svc" = down ]; then
    jq -e '.failure_class == "service_unavailable" and .recommended_action == "retry_new_session"' "$td/task.json" >/dev/null \
      || fail "opencode: recover did not classify service loss: $(cat "$td/task.json")"
  else
    jq -e '.failure_class == "interrupted"' "$td/task.json" >/dev/null || fail "opencode: recover (service up) wrong class"
    last_event "$td" session_interrupted | grep -q '"reason":"recover"' || fail "opencode: recover did not interrupt the live Session"
  fi
done

# The invariant held across the whole suite.
[ ! -f "$stub_dir/invariant-violations" ] \
  || fail "opencode: --standalone touched a linked session: $(cat "$stub_dir/invariant-violations")"

echo "Subagent script tests passed."
