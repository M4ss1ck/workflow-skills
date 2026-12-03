#!/usr/bin/env bash
# Exercise skills/compare/scripts/compare.sh against a throwaway repository.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
compare="$repo_root/skills/compare/scripts/compare.sh"

tmp_root="$(mktemp -d)"
trap 'rm -rf "$tmp_root"' EXIT

# Keep every state path inside the sandbox.
export HOME="$tmp_root/home"
export XDG_STATE_HOME="$tmp_root/state"
mkdir -p "$HOME" "$XDG_STATE_HOME"

fail() { echo "FAIL  $1" >&2; exit 1; }
ok() { echo "ok  $1"; }

run() { bash "$compare" "$@"; }

expect_fail() {
  local what="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    fail "$what: expected a non-zero exit"
  fi
}

# one block of commands per ```bash fenced section, blocks separated by a marker
bash_blocks() {
  awk '
    /^```bash$/ { inb = 1; next }
    /^```$/     { inb = 0; print "@@BLOCK@@"; next }
    inb         { print }
  '
}

[ -x "$compare" ] || fail "missing executable $compare"

# ---------------------------------------------------------------- temp repo
repo="$tmp_root/repo"
git init -q "$repo"
git -C "$repo" config user.email compare@example.com
git -C "$repo" config user.name compare
echo hello >"$repo/README.md"
git -C "$repo" add README.md
git -C "$repo" commit -qm "base commit"
base="$(git -C "$repo" rev-parse HEAD)"
short_base="$(cut -c1-7 <<<"$base")"

# --------------------------------------------------------------------- slug
s1="$(run slug 'opencode-go/deepseek-v4.1-flash')"
s2="$(run slug 'opencode-go/deepseek-v4.1-flash')"
[ "$s1" = "$s2" ] || fail "slug is not deterministic: $s1 != $s2"
[[ "$s1" =~ ^opencode-go-deepseek-v4-1-flash-[0-9a-f]{6}$ ]] \
  || fail "unexpected slug for a dotted model: $s1"
long_model="$(printf 'X%.0s' {1..80})"
long_slug="$(run slug "$long_model")"
[ "${#long_slug}" -eq 47 ] || fail "slug not capped at 40+1+6 chars: $long_slug (${#long_slug})"
[[ "$long_slug" =~ ^[a-z0-9-]+$ ]] || fail "slug has illegal characters: $long_slug"
[ "$(run slug 'a/b')" != "$(run slug 'a-b')" ] || fail "a/b and a-b collide"
ok "slug"

# branch `compare` blocks every compare/... ref, so check it before any exists
git -C "$repo" branch compare "$base"
expect_fail "init with a compare branch in the way" bash -c "cd '$repo' && bash '$compare' init cmp-df a b"
git -C "$repo" branch -D compare >/dev/null

# --------------------------------------------------------------- init happy
out="$(cd "$repo" && run init cmp-one 'provider/alpha' 'provider/beta')"
dir="$(sed -n 's/^dir //p' <<<"$out")"
brief="$(sed -n 's/^brief //p' <<<"$out")"
[ -n "$dir" ] && [ -d "$dir" ] || fail "init printed no usable dir: $out"
common="$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir)"
[ "$dir" = "$common/compare/cmp-one" ] \
  || fail "unexpected comparison dir: $dir (want $common/compare/cmp-one)"
[ "$brief" = "$dir/brief.md" ] || fail "brief path is $brief, want $dir/brief.md"
[ "$(cat "$dir/base")" = "$base" ] || fail "base file does not hold the resolved sha"
[ -d "$dir/evidence" ] || fail "evidence/ not created"
[ -f "$dir/events.log" ] || fail "events.log not created"
[ "$(grep -c . "$dir/candidates")" -eq 2 ] || fail "candidates does not hold two lines"
[ "$(awk -F '\t' 'END { print $3 "\t" $4 }' "$dir/events.log")" = "init	base=$base" ] \
  || fail "init event not logged: $(cat "$dir/events.log")"

mapfile -t cand_lines < <(grep '^candidate ' <<<"$out")
[ "${#cand_lines[@]}" -eq 2 ] || fail "init printed ${#cand_lines[@]} candidate lines"
read -r _ cand_a wt_a br_a <<<"${cand_lines[0]}"
read -r _ cand_b wt_b br_b <<<"${cand_lines[1]}"
for wt in "$wt_a" "$wt_b"; do
  [ -d "$wt" ] || fail "worktree $wt missing"
done
[ "$(git -C "$wt_a" rev-parse HEAD)" = "$base" ] || fail "worktree A not at base"
[ "$(git -C "$wt_b" rev-parse HEAD)" = "$base" ] || fail "worktree B not at base"
[ "$br_a" = "compare/cmp-one/$cand_a" ] || fail "branch A is $br_a"
[ "$br_b" = "compare/cmp-one/$cand_b" ] || fail "branch B is $br_b"
[ "$(git -C "$repo" rev-parse --abbrev-ref "$br_a")" = "$br_a" ] || fail "branch A not created"
[ "$(git -C "$wt_a" rev-parse --abbrev-ref HEAD)" = "$br_a" ] || fail "worktree A not on its branch"
[ "$(awk -F '\t' 'NR==1 { print $2 }' "$dir/candidates")" = "provider/alpha" ] \
  || fail "candidates lost the raw model string"
ok "init happy path"

# ---------------------------------------------------------- init refusals
expect_fail "init with two identical models" bash -c "cd '$repo' && bash '$compare' init cmp-same one one"
expect_fail "init reusing a slug" bash -c "cd '$repo' && bash '$compare' init cmp-one a b"
if (cd "$repo" && run init Bad_Slug a b >/dev/null 2>&1); then
  fail "bad slug accepted"
else
  code=$?
fi
[ "$code" -eq 2 ] || fail "bad slug exited $code, want 2"
long_slug="$(printf 'a%.0s' $(seq 41))"
expect_fail "init with a slug over 40 chars" bash -c "cd '$repo' && bash '$compare' init $long_slug a b"
ok "init refusals"

# a blocked second worktree must roll back the dir, the first worktree and branches
fail_slug_a="$(run slug 'provider/alpha')"
fail_slug_b="$(run slug 'provider/beta')"
wt_parent="$(dirname "$repo")/$(basename "$repo").compare/cmp-fail"
mkdir -p "$wt_parent"
: >"$wt_parent/$fail_slug_b"
expect_fail "init rolls back a failed worktree add" \
  bash -c "cd '$repo' && bash '$compare' init cmp-fail 'provider/alpha' 'provider/beta'"
[ ! -e "$common/compare/cmp-fail" ] || fail "rollback left the comparison dir behind"
[ ! -d "$wt_parent/$fail_slug_a" ] || fail "rollback left the first worktree behind"
if git -C "$repo" rev-parse --verify --quiet "refs/heads/compare/cmp-fail/$fail_slug_a" >/dev/null; then
  fail "rollback left the first branch behind"
fi
ok "init rollback"

# ------------------------------------------------------------------- status
(
  cd "$wt_a"
  echo one >u1.txt
  git add u1.txt
  git commit -qm "unit 1" -m "Compare-Unit: 1"
  echo two >u2.txt
  git add u2.txt
  git commit -qm "unit 2" -m "Compare-Unit: 2"
  echo fix >>u2.txt
  git commit -qam "unit 2 fix" -m "Compare-Unit: 2"
)
: >"$wt_a/scratch.txt"
task_dir="$XDG_STATE_HOME/workflow-skills/subagents/task_fake123"
mkdir -p "$task_dir"
jq -n --arg cwd "$wt_a" '{ cwd: $cwd, state: "awaiting_supervisor" }' >"$task_dir/task.json"

out="$(cd "$repo" && run status cmp-one)"
grep -q '^commits 3$' <<<"$out" || fail "status commits is not 3: $out"
grep -q 'brief.md (missing)$' <<<"$out" || fail "status does not flag a missing brief: $out"
grep -q '^units 1,2$' <<<"$out" || fail "status units is not 1,2: $out"
grep -q '^dirty 1$' <<<"$out" || fail "status dirty is not 1: $out"
grep -q '^task task_fake123 awaiting_supervisor$' <<<"$out" || fail "status missed the task line: $out"
wt_status="$(cd "$wt_a" && run status cmp-one)"
grep -q '^units 1,2$' <<<"$wt_status" \
  || fail "status does not resolve the repo from a candidate worktree: $wt_status"

: >"$common/compare/cmp-one/brief.md"
out="$(cd "$repo" && run status cmp-one)"
grep -q 'brief.md (missing)' <<<"$out" && fail "status flags a brief that exists: $out"
# a directory that is no longer a worktree must not abort the report
mv "$wt_a/.git" "$wt_a/.git.off"
out="$(cd "$repo" && run status cmp-one)" || fail "status aborted on a broken worktree"
grep -q '^dirty n/a (not a git worktree)$' <<<"$out" || fail "broken worktree not reported: $out"
grep -q "^candidate $(sed -n 2p "$common/compare/cmp-one/candidates" | cut -f1)$" <<<"$out" \
  || fail "status stopped before the second candidate: $out"
mv "$wt_a/.git.off" "$wt_a/.git"

git -C "$repo" worktree remove "$wt_b"
git -C "$repo" branch -D "$br_b" >/dev/null
out="$(cd "$repo" && run status cmp-one)"
grep -q "^branch $br_b (missing)$" <<<"$out" || fail "branch removal not reported: $out"
grep -q "^worktree $wt_b (missing)$" <<<"$out" || fail "worktree removal not reported: $out"

out="$(cd "$repo" && run status)"
grep -q "^cmp-one	$short_base	2 candidates$" <<<"$out" || fail "no-arg listing wrong: $out"
ok "status"

# ---------------------------------------------------------------------- log
(cd "$repo" && run log cmp-one "$cand_a" started "hello world")
[ "$(awk -F '\t' 'END { print $2 "\t" $3 "\t" $4 }' "$dir/events.log")" = "$cand_a	started	hello world" ] \
  || fail "log line wrong: $(tail -n 1 "$dir/events.log")"
expect_fail "log with an unknown candidate" bash -c "cd '$repo' && bash '$compare' log cmp-one nope-123 started x"
expect_fail "log with an unknown comparison" bash -c "cd '$repo' && bash '$compare' log cmp-nope '$cand_a' started x"
ok "log"

# ------------------------------------------------------------- cleanup-cmds
out="$(cd "$repo" && run init cmp-clean 'provider/alpha' 'provider/beta')"
mapfile -t cand_lines < <(grep '^candidate ' <<<"$out")
read -r _ cand_a2 wt_a2 br_a2 <<<"${cand_lines[0]}"
read -r _ cand_b2 wt_b2 br_b2 <<<"${cand_lines[1]}"
clean_dir="$(sed -n 's/^dir //p' <<<"$out")"

discarded="$(cd "$repo" && run cleanup-cmds cmp-clean "$cand_b2")"
grep -q '^Cleanup ' <<<"$discarded" || fail "cleanup output has no intro line"
grep -q "worktree remove $wt_b2" <<<"$discarded" || fail "no worktree remove line: $discarded"
grep -qi 'uncommitted' <<<"$discarded" || fail "no note about uncommitted changes"
grep -q 'branch -D ' <<<"$discarded" || fail "discarded cleanup does not use branch -D"
grep -q ' push ' <<<"$discarded" && fail "push line printed without an upstream"
grep -q 'worktree remove /' <<<"$discarded" || fail "worktree path is not absolute"
grep -q '^git -C /' <<<"$discarded" || fail "commands are not rooted at the absolute repo path"

printf '%s\n' "$discarded" | bash_blocks >"$tmp_root/discarded-blocks"
[ "$(grep -c '@@BLOCK@@' "$tmp_root/discarded-blocks")" -eq 2 ] || fail "want 2 bash blocks in discarded cleanup"
grep -v '^@@BLOCK@@$' "$tmp_root/discarded-blocks" >"$tmp_root/discarded-run.sh"
if ! (cd / && bash "$tmp_root/discarded-run.sh") >"$tmp_root/discard.err" 2>&1; then
  fail "discarded cleanup commands failed from /: $(cat "$tmp_root/discard.err"); commands: $(cat "$tmp_root/discarded-run.sh")"
fi
[ ! -d "$wt_b2" ] || fail "worktree survived the discarded cleanup"
if git -C "$repo" rev-parse --verify --quiet "refs/heads/$br_b2" >/dev/null; then
  fail "branch survived the discarded cleanup"
fi
ok "cleanup-cmds discarded"

# a bare remote and a pushed branch give the push --delete line
remote="$tmp_root/remote.git"
git init -q --bare "$remote"
git -C "$repo" remote add origin "$remote"
git -C "$repo" push -q -u origin "refs/heads/$br_a2:refs/heads/$br_a2"

picked="$(cd "$repo" && run cleanup-cmds cmp-clean "$cand_a2" --picked)"
grep -q "gh pr view $br_a2 --json state -q .state)\" = MERGED \] && git -C .* branch -D $br_a2" <<<"$picked" \
  || fail "--picked branch delete is not gated on a merged PR: $picked"
grep -qi 'merged' <<<"$picked" || fail "--picked does not explain the merge gate"
grep -q "push origin --delete $br_a2" <<<"$picked" || fail "no push --delete line: $picked"
grep -q "worktree remove $wt_a2" <<<"$picked" || fail "--picked lost the worktree remove: $picked"

printf '%s\n' "$picked" | bash_blocks >"$tmp_root/picked-blocks"
last=""
buf=""
while IFS= read -r line; do
  if [ "$line" = "@@BLOCK@@" ]; then
    last="$buf"
    buf=""
  else
    buf+="$line"$'\n'
  fi
done <"$tmp_root/picked-blocks"
[ -n "$last" ] || fail "no bash block in --picked output"
grep -q "^rmdir " <<<"$last" || fail "last --picked block is not the folder rmdir: $last"
grep -q "^rm -r $clean_dir$" <<<"$picked" || fail "--picked lost the comparison rm: $picked"
ok "cleanup-cmds picked"

# the merge gate runs for real: a stub gh says MERGED, then OPEN
stub_bin="$tmp_root/stub-bin"
mkdir -p "$stub_bin"
gate="$(grep 'gh pr view' <<<"$picked")"
git -C "$repo" branch gate-open HEAD
open_gate="${gate//$br_a2/gate-open}"
printf '#!/bin/sh\necho OPEN\n' >"$stub_bin/gh"; chmod +x "$stub_bin/gh"
(cd / && PATH="$stub_bin:$PATH" bash -c "$open_gate") || true
git -C "$repo" show-ref --verify --quiet refs/heads/gate-open || fail "merge gate deleted a branch whose PR is open"
printf '#!/bin/sh\necho MERGED\n' >"$stub_bin/gh"
(cd / && PATH="$stub_bin:$PATH" bash -c "$open_gate")
git -C "$repo" show-ref --verify --quiet refs/heads/gate-open && fail "merge gate kept a branch whose PR is merged"
ok "cleanup-cmds merge gate"

# slug needs no repository
(cd / && run slug a/b) | grep -Eq '^a-b-[0-9a-f]{6}$' || fail "slug fails outside a git repository"
ok "slug outside a repo"

expect_fail "cleanup-cmds with an unknown candidate" \
  bash -c "cd '$repo' && bash '$compare' cleanup-cmds cmp-clean nope-123"
expect_fail "cleanup-cmds with an unknown comparison" \
  bash -c "cd '$repo' && bash '$compare' cleanup-cmds cmp-nope '$cand_a2'"

# ------------------------------------------------------------------ --base
git -C "$repo" commit -q --allow-empty -m "second commit"
out="$(cd "$repo" && run init cmp-base alpha beta --base "$base")"
base_dir="$(sed -n 's/^dir //p' <<<"$out")"
[ "$(cat "$base_dir/base")" = "$base" ] || fail "--base did not record the requested commit"
mapfile -t cand_lines < <(grep '^candidate ' <<<"$out")
for line in "${cand_lines[@]}"; do
  read -r _ _ wt _ <<<"$line"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$base" ] || fail "worktree not based at --base"
done
ok "--base"

echo "all compare helper tests passed"
