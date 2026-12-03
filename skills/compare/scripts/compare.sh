#!/usr/bin/env bash
# model-compare: deterministic bookkeeping for a compare run.
# Runs the same work through two candidates and records where each lives.
# Terms are in GLOSSARY.md, section "Compare". Nothing here calls a model.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: compare.sh <command> [args]

  slug MODEL                              print the candidate slug for MODEL
  init SLUG MODEL_A MODEL_B [--base REF]  create both candidate worktrees and branches
  log SLUG CAND_SLUG EVENT [TEXT...]      append one event to the comparison log
  status [SLUG]                           list comparisons, or one in detail
  cleanup-cmds SLUG CAND_SLUG [--picked]  print the cleanup commands, never run them

SLUG matches ^[a-z0-9]+(-[a-z0-9]+)*$. CAND_SLUG may be "-" for log.
EOF
}

die() { echo "model-compare: $*" >&2; exit 1; }
bad_usage() { echo "model-compare: $*" >&2; echo >&2; usage >&2; exit 2; }
reject_slug() { echo "model-compare: $*" >&2; exit 2; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

resolve_paths() {
  COMMON="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    || die "not inside a git repository"
  case "$COMMON" in
    */.git) REPO="$(dirname "$COMMON")" ;;
    *)
      REPO="$(git worktree list --porcelain 2>/dev/null \
        | awk 'NR == 1 && $1 == "worktree" { print substr($0, 10); exit }')"
      [ -n "$REPO" ] || REPO="$(dirname "$COMMON")"
      ;;
  esac
}

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum
  else
    shasum -a 256
  fi | cut -d' ' -f1
}

# Lowercase, collapse runs outside [a-z0-9] to '-', cap the stem at 40 chars,
# then append the raw string's hash so two models never share a slug.
cand_slug() {
  local raw="$1" stem hash
  stem="$(printf '%s' "$raw" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9][^a-z0-9]*/-/g' -e 's/^-//' -e 's/-$//')"
  stem="${stem:0:40}"
  stem="${stem%-}"
  hash="$(printf '%s' "$raw" | sha256_hex | cut -c1-6)"
  printf '%s-%s\n' "$stem" "$hash"
}

load_comparison() {
  local slug="$1"
  case "$slug" in
    ''|*[!a-z0-9-]*) die "unknown comparison: $slug" ;;
  esac
  COMP_DIR="$COMMON/compare/$slug"
  [ -d "$COMP_DIR" ] || die "no such comparison: $slug ($COMP_DIR)"
  [ -f "$COMP_DIR/candidates" ] || die "comparison $slug has no candidates file"
}

candidate_exists() {
  awk -F '\t' -v c="$1" '$1 == c { found = 1 } END { exit(found ? 0 : 1) }' \
    "$COMP_DIR/candidates"
}

candidate_record() {
  awk -F '\t' -v c="$1" '$1 == c { print; exit }' "$COMP_DIR/candidates"
}

cmd_slug() {
  [ $# -eq 1 ] || bad_usage "slug needs exactly one MODEL"
  cand_slug "$1"
}

cmd_init() {
  local slug="" model_a="" model_b="" base_ref="HEAD"
  local -a positional=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --base)
        [ $# -ge 2 ] || bad_usage "--base needs a REF"
        base_ref="$2"; shift 2 ;;
      --base=*) base_ref="${1#--base=}"; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) bad_usage "unknown option: $1" ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  [ "${#positional[@]}" -eq 3 ] \
    || bad_usage "init needs SLUG MODEL_A MODEL_B [--base REF]"
  slug="${positional[0]}"
  model_a="${positional[1]}"
  model_b="${positional[2]}"

  [[ "$slug" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] \
    || reject_slug "invalid comparison slug '$slug': it must match ^[a-z0-9]+(-[a-z0-9]+)*$"
  # routing assignments (compare-SLUG-a-uN) are capped at 64 characters
  [ "${#slug}" -le 40 ] || reject_slug "comparison slug '$slug' is longer than 40 characters"
  [ "$model_a" != "$model_b" ] \
    || die "the two candidates must use different models (both are '$model_a')"

  COMP_DIR="$COMMON/compare/$slug"
  [ -e "$COMP_DIR" ] && die "comparison '$slug' already exists at $COMP_DIR"

  local cand_a cand_b branch_a branch_b
  cand_a="$(cand_slug "$model_a")"
  cand_b="$(cand_slug "$model_b")"
  branch_a="compare/$slug/$cand_a"
  branch_b="compare/$slug/$cand_b"

  local branch
  for branch in "$branch_a" "$branch_b"; do
    git check-ref-format --branch "$branch" >/dev/null 2>&1 \
      || die "invalid branch name: $branch"
    git show-ref --verify --quiet "refs/heads/$branch" \
      && die "branch already exists: $branch"
  done
  git show-ref --verify --quiet "refs/heads/compare/$slug" \
    && die "a branch named compare/$slug already exists (directory/file conflict)"
  git show-ref --verify --quiet "refs/heads/compare" \
    && die "a branch named compare already exists (directory/file conflict)"

  local base_sha
  base_sha="$(git rev-parse --verify --quiet "$base_ref^{commit}")" \
    || die "cannot resolve base ref: $base_ref"

  local wt_a wt_b
  wt_a="$(dirname "$REPO")/$(basename "$REPO").compare/$slug/$cand_a"
  wt_b="$(dirname "$REPO")/$(basename "$REPO").compare/$slug/$cand_b"

  mkdir -p "$COMP_DIR/evidence"
  printf '%s\n' "$base_sha" >"$COMP_DIR/base"
  printf '%s\t%s\t%s\t%s\n' "$cand_a" "$model_a" "$wt_a" "$branch_a" >"$COMP_DIR/candidates"
  printf '%s\t%s\t%s\t%s\n' "$cand_b" "$model_b" "$wt_b" "$branch_b" >>"$COMP_DIR/candidates"
  : >"$COMP_DIR/events.log"

  local -a created_wt=() created_br=()
  rollback() {
    local i
    for i in "${!created_wt[@]}"; do
      git -C "$REPO" worktree remove --force "${created_wt[$i]}" >/dev/null 2>&1 || true
      git -C "$REPO" branch -D "${created_br[$i]}" >/dev/null 2>&1 || true
    done
    rm -rf "$COMP_DIR"
  }

  local wt br
  for wt in "$wt_a" "$wt_b"; do
    if [ "$wt" = "$wt_a" ]; then
      br="$branch_a"
    else
      br="$branch_b"
    fi
    mkdir -p "$(dirname "$wt")"
    if ! git -C "$REPO" worktree add -q -b "$br" "$wt" "$base_sha"; then
      rollback
      die "could not create worktree $wt on $br; removed what this run created"
    fi
    created_wt+=("$wt")
    created_br+=("$br")
  done

  printf '%s\t-\tinit\tbase=%s\n' "$(now_iso)" "$base_sha" >>"$COMP_DIR/events.log"

  printf 'dir %s\n' "$COMP_DIR"
  printf 'brief %s/brief.md\n' "$COMP_DIR"
  printf 'candidate %s %s %s\n' "$cand_a" "$wt_a" "$branch_a"
  printf 'candidate %s %s %s\n' "$cand_b" "$wt_b" "$branch_b"
}

cmd_log() {
  [ $# -ge 3 ] || bad_usage "log needs SLUG CAND_SLUG EVENT [TEXT...]"
  local slug="$1" cand="$2" event="$3"
  shift 3
  local text="$*"
  load_comparison "$slug"
  [ "$cand" = "-" ] || candidate_exists "$cand" \
    || die "no candidate '$cand' in comparison '$slug'"
  printf '%s\t%s\t%s\t%s\n' "$(now_iso)" "$cand" "$event" "$text" >>"$COMP_DIR/events.log"
}

cmd_status() {
  local slug="${1:-}"
  if [ -z "$slug" ]; then
    [ -d "$COMMON/compare" ] || exit 0
    local d name sha n
    for d in "$COMMON"/compare/*/; do
      [ -d "$d" ] || continue
      name="$(basename "$d")"
      sha="$(cat "$d/base" 2>/dev/null || true)"
      n="$(grep -c . "$d/candidates" 2>/dev/null || true)"
      [ -n "$n" ] || n=0
      printf '%s\t%s\t%s candidates\n' "$name" "$(printf '%s' "$sha" | cut -c1-7)" "$n"
    done
    exit 0
  fi

  load_comparison "$slug"
  local base_sha cand model wt br
  base_sha="$(cat "$COMP_DIR/base" 2>/dev/null || true)"
  if [ -f "$COMP_DIR/brief.md" ]; then
    printf 'brief %s/brief.md\n' "$COMP_DIR"
  else
    printf 'brief %s/brief.md (missing)\n' "$COMP_DIR"
  fi
  while IFS=$'\t' read -r cand model wt br; do
    [ -n "$cand" ] || continue
    printf 'candidate %s\n' "$cand"
    printf 'model %s\n' "$model"

    local br_exists=0
    git -C "$REPO" show-ref --verify --quiet "refs/heads/$br" && br_exists=1
    if [ "$br_exists" -eq 1 ]; then
      printf 'branch %s\n' "$br"
    else
      printf 'branch %s (missing)\n' "$br"
    fi
    if [ -d "$wt" ]; then
      printf 'worktree %s\n' "$wt"
    else
      printf 'worktree %s (missing)\n' "$wt"
    fi

    local commits=0 units="" dirty last
    if [ "$br_exists" -eq 1 ]; then
      commits="$(git -C "$REPO" rev-list --count "$base_sha..$br" 2>/dev/null || echo 0)"
      units="$(git -C "$REPO" log --reverse \
        --format='%(trailers:key=Compare-Unit,valueonly)' "$base_sha..$br" 2>/dev/null \
        | grep -v '^[[:space:]]*$' || true)"
      units="$(printf '%s\n' "$units" | grep . | awk '!seen[$0]++' | paste -sd, - || true)"
    fi
    [ -n "$units" ] || units="none"
    printf 'commits %s\n' "$commits"
    printf 'units %s\n' "$units"

    if [ -d "$wt" ]; then
      if git -C "$wt" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        dirty="$(git -C "$wt" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
      else
        dirty="n/a (not a git worktree)"
      fi
    else
      dirty="n/a"
    fi
    printf 'dirty %s\n' "$dirty"

    last="$(awk -F '\t' -v c="$cand" '$2 == c { line = $0 } END { if (line != "") print line; else print "none" }' \
      "$COMP_DIR/events.log")"
    printf 'last_event %s\n' "$last"

    local state_root tj tcwd id st
    state_root="${XDG_STATE_HOME:-$HOME/.local/state}/workflow-skills/subagents"
    if [ -d "$state_root" ]; then
      while IFS= read -r -d '' tj; do
        tcwd="$(jq -r '.cwd // empty' "$tj" 2>/dev/null || true)"
        [ "$tcwd" = "$wt" ] || continue
        id="$(basename "$(dirname "$tj")")"
        st="$(jq -r '.state // empty' "$tj" 2>/dev/null || true)"
        printf 'task %s %s\n' "$id" "$st"
      done < <(find "$state_root" -type f -name task.json -print0 2>/dev/null)
    fi
  done <"$COMP_DIR/candidates"
}

cmd_cleanup_cmds() {
  local slug="" cand="" picked=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --picked) picked=1; shift ;;
      -h|--help) usage; exit 0 ;;
      -*) bad_usage "unknown option: $1" ;;
      *)
        if [ -z "$slug" ]; then
          slug="$1"
        elif [ -z "$cand" ]; then
          cand="$1"
        else
          bad_usage "cleanup-cmds needs SLUG CAND_SLUG [--picked]"
        fi
        shift ;;
    esac
  done
  [ -n "$slug" ] && [ -n "$cand" ] \
    || bad_usage "cleanup-cmds needs SLUG CAND_SLUG [--picked]"

  load_comparison "$slug"
  candidate_exists "$cand" || die "no candidate '$cand' in comparison '$slug'"
  local record wt br
  record="$(candidate_record "$cand")"
  IFS=$'\t' read -r _ _ wt br <<<"$record"

  printf 'Cleanup commands for candidate %s in comparison %s. Run them in order; each works from any directory.\n\n' \
    "$cand" "$slug"

  printf '```bash\n'
  printf 'git -C %q worktree remove %q\n' "$REPO" "$wt"
  printf '```\n\n'
  printf 'That command refuses a worktree with uncommitted changes; commit, stash, or remove it by hand first.\n\n'

  if [ "$picked" -eq 1 ]; then
    # A squash or rebase merge leaves the branch unmerged in git's eyes, so
    # `branch -d` would always refuse; gate the force delete on the PR instead.
    printf '```bash\n'
    printf '[ "$(cd %q && gh pr view %q --json state -q .state)" = MERGED ] && git -C %q branch -D %q\n' \
      "$REPO" "$br" "$REPO" "$br"
    printf '```\n\n'
    printf 'It deletes the branch only once its PR is merged (needs `gh`); otherwise it does nothing.\n\n'
  else
    printf '```bash\n'
    printf 'git -C %q branch -D %q\n' "$REPO" "$br"
    printf '```\n\n'
  fi

  local upstream remote remote_branch
  upstream="$(git -C "$REPO" rev-parse --abbrev-ref "$br@{upstream}" 2>/dev/null || true)"
  if [ -n "$upstream" ]; then
    remote="${upstream%%/*}"
    remote_branch="${upstream#*/}"
    printf '```bash\n'
    printf 'git -C %q push %q --delete %q\n' "$REPO" "$remote" "$remote_branch"
    printf '```\n\n'
  fi

  if [ "$picked" -eq 1 ]; then
    printf '```bash\n'
    printf 'rm -r %q\n' "$COMP_DIR"
    printf '```\n\n'
    printf '```bash\n'
    printf 'rmdir %q %q\n' "$(dirname "$wt")" "$(dirname "$(dirname "$wt")")"
    printf '```\n\n'
    printf 'rmdir removes the now-empty worktree folders and refuses any that still hold something.\n'
  fi
}

[ $# -gt 0 ] || bad_usage "missing command"
cmd="$1"
shift
case "$cmd" in
  -h|--help) usage; exit 0 ;;
  slug) cmd_slug "$@"; exit 0 ;;
esac

resolve_paths
case "$cmd" in
  init) cmd_init "$@" ;;
  log) cmd_log "$@" ;;
  status) cmd_status "$@" ;;
  cleanup-cmds) cmd_cleanup_cmds "$@" ;;
  *) bad_usage "unknown command: $cmd" ;;
esac
