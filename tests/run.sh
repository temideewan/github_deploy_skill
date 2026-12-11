#!/usr/bin/env bash
# Runs promote.sh against a fake `gh` (tests/fake-gh) and a local bare git
# remote. The fake merges for real, so each test can check what landed where.
# No network, no GitHub. Usage: bash tests/run.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PROMOTE="$ROOT/skills/deploy/scripts/promote.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILURES=""
N=0

# --- fixtures -----------------------------------------------------------------
# A fresh remote where development is ahead of staging, and staging ahead of
# main; a clone of it; fake-gh state; and the example config, made fast.
setup() {
  N=$((N + 1))
  T="$WORK/t$N"
  REMOTE="$T/remote.git"
  mkdir -p "$T/gh/prs" "$T/bin"
  cp "$ROOT/tests/fake-gh" "$T/bin/gh"
  git init -q --bare "$REMOTE"
  git init -q "$T/seed"
  (
    cd "$T/seed" || exit 1
    git config user.email t@example.com
    git config user.name test
    git checkout -q -b main
    echo 1 >f && git add f && git commit -qm one
    git checkout -q -b staging && echo 2 >f && git commit -qam two
    git checkout -q -b development && echo 3 >f && git commit -qam three
    git remote add origin "$REMOTE"
    git push -q origin main staging development
  )
  git clone -q "$REMOTE" "$T/repo" 2>/dev/null
  config '.'
}

# config <jq filter>: the example config, fast timings, then the filter.
config() {
  jq '.checks.registerDelaySeconds = 0 | .checks.pollIntervalSeconds = 1 | .checks.noChecksTimeoutSeconds = 3 | .checks.mergeTimeoutSeconds = 5 | .checks.headSyncTimeoutSeconds = 5 | .checks.settleSeconds = 0 | .checks.checksTimeoutSeconds = 3 | '"$1" \
    "$ROOT/skills/deploy/deploy.config.example.json" >"$T/repo/deploy.config.json"
}

run() { # runs promote.sh in the clone; sets OUT and CODE
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" "${TEST_BASH:-bash}" "$PROMOTE" "$@" 2>&1)
  CODE=$?
}
gh_() { (cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" gh "$@"); }

# feature <n> <base> <title> [extra json]: an open PR from branch feature-<n>,
# one commit ahead of <base>.
feature() {
  local w="$T/w$1"
  git clone -q "$REMOTE" "$w" 2>/dev/null
  (
    cd "$w" || exit 1
    git config user.email t@example.com; git config user.name test
    git checkout -q -b "feature-$1" "origin/$2"
    echo "$1" >"feature-$1" && git add . && git commit -qm "feature $1"
    git push -q origin "feature-$1"
  )
  rm -rf "$w"
  local extra="${4:-}"
  [ -n "$extra" ] || extra='{}'
  jq -n --argjson n "$1" --arg base "$2" --arg title "$3" --argjson extra "$extra" \
    '{number: $n, baseRefName: $base, headRefName: "feature-\($n)", state: "OPEN", title: $title} + $extra' >"$T/gh/prs/$1.json"
}
merged_feature() { feature "$@"; gh_ pr merge "$1" --merge >/dev/null; }

# open_pr <n> <head> <base> [extra json]: an open promotion PR.
open_pr() {
  local extra="${4:-}"
  [ -n "$extra" ] || extra='{}'
  jq -n --argjson n "$1" --arg head "$2" --arg base "$3" --argjson extra "$extra" \
    '{number: $n, baseRefName: $base, headRefName: $head, state: "OPEN", title: "Promote"} + $extra' >"$T/gh/prs/$1.json"
}

# Is commit-ish $1 (a remote branch or sha) contained in remote branch $2?
on_branch() { git --git-dir="$REMOTE" merge-base --is-ancestor "$1" "refs/heads/$2"; }
lands() { on_branch "refs/heads/feature-$1" "$2"; }

check() { # check <description> <condition...>
  local desc="$1"; shift
  if "$@"; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    FAILURES="$FAILURES
--- FAIL: $desc
$OUT"
  fi
}
has() { printf '%s' "$OUT" | grep -qF -- "$1"; }
hasnt() { ! has "$1"; }
file_has() { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
no_file() { [ ! -f "$1" ]; }
not() { ! "$@"; }
json_is() { printf '%s' "$OUT" | jq -e "$1" >/dev/null 2>&1; }

# --- the normal path ------------------------------------------------------------
t_staging() {
  setup
  feature 42 development "Add login"
  run 42 staging
  check "staging: exit 0" test "$CODE" -eq 0
  check "staging: merges the feature PR" file_has "$T/gh/merged" "merged 42 --merge"
  check "staging: opens development -> staging titled Development" file_has "$T/gh/created" "created 100 development -> staging title=Development"
  check "staging: merges the promotion" file_has "$T/gh/merged" "merged 100 --merge"
  check "staging: stops at staging" hasnt "-> main"
  check "staging: reports DONE" has "DONE: #42 is on staging (staging)"
  check "staging: HOP lines" has "HOP 100 development -> staging merged"
  check "staging: the feature really is on staging" lands 42 staging
  check "staging: and not on main" not lands 42 main
  check "staging: merges only the commit it checked" file_has "$T/gh/calls" "pr merge 100 --merge --match-head-commit"
}

t_prod_alias_and_reuse() {
  setup
  merged_feature 42 development "Add login"
  open_pr 77 development staging
  run "https://github.com/acme/app/pull/42" Production --yes
  check "prod: exit 0" test "$CODE" -eq 0
  check "prod: already-merged feature is skipped" has "HOP 42 feature -> development skipped"
  check "prod: reuses the open development -> staging PR" file_has "$T/gh/merged" "merged 77 --merge"
  check "prod: opens staging -> main titled Staging" file_has "$T/gh/created" "created 100 staging -> main title=Staging"
  check "prod: doesn't open a second development -> staging PR" not file_has "$T/gh/created" "development -> staging"
  check "prod: DONE on prod" has "DONE: #42 is on prod (main)"
  check "prod: the feature really is on main" lands 42 main
}

t_hotfix_starts_midway() {
  setup
  feature 50 staging "Hotfix"
  run 50 prod --yes
  check "hotfix: merges into staging" file_has "$T/gh/merged" "merged 50 --merge"
  check "hotfix: no development -> staging hop" hasnt "development -> staging"
  check "hotfix: promotes staging -> main" file_has "$T/gh/created" "staging -> main"
  check "hotfix: lands on main" lands 50 main
}

t_custom_flow_and_templates() {
  setup
  cat >"$T/repo/deploy.config.json" <<'JSON'
{
  "branches": ["development", "staging", "main"],
  "environments": { "live": { "branch": "main" } },
  "mergeMethod": "squash",
  "promotionMergeMethod": "merge",
  "promotionPr": { "title": "Promote {head} to {Base}", "titles": { "main": "Release #{pr} to {env}" } },
  "checks": { "registerDelaySeconds": 0, "pollIntervalSeconds": 1, "settleSeconds": 0, "waitForChecks": false }
}
JSON
  feature 42 development "Add login"
  run 42 live
  check "custom: exit 0" test "$CODE" -eq 0
  check "custom: squash for the feature PR" file_has "$T/gh/merged" "merged 42 --squash"
  check "custom: merge for promotions" file_has "$T/gh/merged" "merged 100 --merge"
  check "custom: title template" file_has "$T/gh/created" "title=Promote development to Staging"
  check "custom: per-branch title" file_has "$T/gh/created" "title=Release #42 to live"
  check "custom: no checks called" not file_has "$T/gh/calls" "pr checks"
  check "custom: confirms the squash commit reached main" has "is on main"
}

t_squashed_promotions() {
  setup
  config '.promotionMergeMethod = "squash"'
  feature 42 development "Add login"
  run 42 staging
  check "squashed promotions: exit 0" test "$CODE" -eq 0
  check "squashed promotions: done, but says it's not verified" has "DONE: #42 is on staging (staging) (not verified: a promotion was squashed or rebased"
}

# --- stopping -------------------------------------------------------------------
t_failed_checks() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/fail-42"
  run 42 staging
  check "failed checks: exit 1" test "$CODE" -eq 1
  check "failed checks: STOPPED" has "STOPPED: checks did not pass on #42"
  check "failed checks: shows the check" has "https://ci.example/42"
  check "failed checks: nothing merged" no_file "$T/gh/merged"
}

t_pending_checks() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/pending-42"
  run 42 staging
  check "pending checks: STOPPED after the timeout" has "STOPPED: checks on #42 are still running after 3s"
  check "pending checks: nothing merged" no_file "$T/gh/merged"
}

t_merge_blocked() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/mergefail-100"
  run 42 staging
  check "merge blocked: STOPPED on the promotion" has "STOPPED: merge failed on #100"
  check "merge blocked: exit 1" test "$CODE" -eq 1
}

t_pr_past_target() {
  setup
  feature 51 main "Into main"
  run 51 staging
  check "past target: refused" has "which is past staging"
}

t_unknown_env() {
  setup
  feature 42 development "x"
  run 42 qa
  check "unknown env: lists known ones" has "unknown environment 'qa'. Known: staging, stage, prod, production, live"
}

t_closed_pr() {
  setup
  feature 42 development "x" '{"state":"CLOSED"}'
  run 42 staging
  check "closed PR: refused" has "STOPPED: PR #42 is CLOSED"
}

# --- review findings --------------------------------------------------------------
# A repo with no CI: no checks ever appear. Before, this stopped at once.
t_no_checks() {
  setup
  feature 42 development "Add login"
  echo >"$T/gh/nochecks-42"
  echo >"$T/gh/nochecks-100"
  run 42 staging
  check "no checks: exit 0" test "$CODE" -eq 0
  check "no checks: waits, then treats it as none" has "#42: no checks reported after 3s, treating as none"
  check "no checks: merges" lands 42 staging
}

# Checks that take a moment to appear are waited for, then watched.
t_checks_appear_late() {
  setup
  feature 42 development "Add login"
  echo 2 >"$T/gh/nochecks-42"
  touch "$T/gh/fail-42"
  run 42 staging
  check "late checks: waited for, then they fail" has "STOPPED: checks did not pass on #42"
  check "late checks: nothing merged" no_file "$T/gh/merged"
}

# A clone that only knows one branch (as CI checkouts often are).
t_single_branch_clone() {
  setup
  rm -rf "$T/repo"
  git clone -q --single-branch --branch development "$REMOTE" "$T/repo" 2>/dev/null
  config '.'
  feature 42 development "Add login"
  run 42 prod --yes
  check "single-branch clone: exit 0" test "$CODE" -eq 0
  check "single-branch clone: opens both promotions" file_has "$T/gh/created" "staging -> main"
  check "single-branch clone: lands on main" lands 42 main
}

t_nothing_to_promote() {
  setup
  merged_feature 42 development "Add login"
  git --git-dir="$REMOTE" update-ref refs/heads/staging refs/heads/development
  run 42 staging
  check "nothing to promote: exit 0" test "$CODE" -eq 0
  check "nothing to promote: hop skipped" has "HOP - development -> staging skipped"
  check "nothing to promote: no PR opened" no_file "$T/gh/created"
  check "nothing to promote: confirmed on staging" has "DONE: #42 is on staging"
}

# A merge queue: `gh pr merge` succeeds, but the PR merges later.
t_merge_queue() {
  setup
  feature 42 development "Add login"
  echo 2 >"$T/gh/queue-42"
  run 42 staging
  check "merge queue: waits for the merge" has "#42: not merged yet (merge queue or auto-merge), waiting"
  check "merge queue: then promotes" has "HOP 100 development -> staging merged"
  check "merge queue: lands" lands 42 staging
}

t_merge_queue_stuck() {
  setup
  merged_feature 42 development "Add login"
  open_pr 77 development staging
  touch "$T/gh/queue-77"
  run 42 prod --yes
  check "stuck queue: exit 1" test "$CODE" -eq 1
  check "stuck queue: STOPPED" has "STOPPED: #77 is still not merged after 5s"
  check "stuck queue: doesn't promote staging -> main" no_file "$T/gh/created"
  check "stuck queue: no DONE" hasnt "DONE"
  # Once it merges, the same command finishes the job.
  rm -f "$T/gh/queue-77"
  run 42 prod --yes
  check "stuck queue: re-run finishes" has "DONE: #42 is on prod (main)"
  check "stuck queue: re-run lands" lands 42 main
}

# GitHub says merged, but the code isn't on the target.
t_phantom_merge() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/phantom-100"
  run 42 staging
  check "phantom merge: caught" has "is not on staging, although every hop reported success"
  check "phantom merge: exit 1" test "$CODE" -eq 1
}

# A check that only starts after the first ones pass (e.g. a workflow_run).
t_late_check() {
  setup
  config '.checks.settleSeconds = 3'
  feature 42 development "Add login"
  echo 2 >"$T/gh/late-42" # the first read is promote.sh looking up the PR
  touch "$T/gh/latefail-42"
  run 42 staging
  check "late check: waits after the first pass" has "#42: checks passed; waiting 3s in case more start"
  check "late check: sees the late failure" has "STOPPED: checks did not pass on #42"
  check "late check: shows it" has "https://ci.example/late/42"
  check "late check: nothing merged" no_file "$T/gh/merged"
}

t_late_check_passes() {
  setup
  config '.checks.settleSeconds = 2'
  feature 42 development "Add login"
  echo 1 >"$T/gh/late-42"
  run 42 staging
  check "late check passes: exit 0" test "$CODE" -eq 0
  check "late check passes: lands" lands 42 staging
}

# --no-wait: return at once while CI runs; the same command continues later.
t_no_wait() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/pending-42"
  run 42 staging --no-wait
  check "no-wait: exit 3" test "$CODE" -eq 3
  check "no-wait: says what it waits for" has "WAITING: checks are still running on #42"
  check "no-wait: nothing merged" no_file "$T/gh/merged"
  check "no-wait: didn't block" test "$(grep -c 'pr view 42' "$T/gh/calls")" -le 3
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" bash "$PROMOTE" 42 staging --no-wait --json 2>/dev/null)
  check "no-wait: json status waiting" bash -c "printf '%s' '$OUT' | jq -e '.status == \"waiting\"' >/dev/null"
  rm "$T/gh/pending-42"
  echo 99 >"$T/gh/nochecks-100"
  run 42 staging --no-wait
  check "no-wait: merges, then waits for the promotion's checks" has "WAITING: #100 has no checks yet"
  check "no-wait: feature merged" file_has "$T/gh/merged" "merged 42"
  rm "$T/gh/nochecks-100"
  run 42 staging --no-wait
  check "no-wait: third run finishes" has "DONE: #42 is on staging"
  check "no-wait: lands" lands 42 staging
}

t_no_wait_queue() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/queue-42"
  run 42 staging --no-wait
  check "no-wait queue: exit 3" test "$CODE" -eq 3
  check "no-wait queue: waiting on the queue" has "WAITING: #42 is queued to merge"
  rm "$T/gh/queue-42"
  run 42 staging --no-wait
  check "no-wait queue: re-run finishes once it merged" has "DONE: #42 is on staging"
}

# --- CodeRabbit review --------------------------------------------------------------
# A depth-1 clone has no history to trace the merge commit: GitHub is asked.
t_shallow_clone_verifies() {
  setup
  rm -rf "$T/repo"
  git clone -q --depth 1 --no-single-branch "file://$REMOTE" "$T/repo" 2>/dev/null
  config '.'
  feature 42 development "Add login"
  run 42 prod --yes
  check "shallow clone: exit 0" test "$CODE" -eq 0
  check "shallow clone: verified on main" has "#42's merge commit"
  check "shallow clone: no false alarm" hasnt "not on main"
  check "shallow clone: asked GitHub" file_has "$T/gh/calls" "/compare/"
}

# A merge queue that squashes, although promotions are configured to merge.
t_queue_squashes_promotion() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/squashqueue-100"
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" bash "$PROMOTE" 42 staging --json 2>/dev/null)
  check "queue squashes: done, not verified" bash -c "printf '%s' '$OUT' | jq -e '.status == \"done\" and .verified == false' >/dev/null"
}

t_verified_in_json() {
  setup
  feature 42 development "Add login"
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" bash "$PROMOTE" 42 staging --json 2>/dev/null)
  check "json: verified true" bash -c "printf '%s' '$OUT' | jq -e '.verified == true and (.head | length) == 40' >/dev/null"
}

# A failed merge whose output mentions a queue is still a failure.
t_queue_warning_is_not_queued() {
  setup
  feature 42 development "Add login"
  echo "! The merge strategy for development is set by the merge queue" >"$T/gh/mergefail-42"
  run 42 staging
  check "queue warning: STOPPED" has "STOPPED: merge failed on #42"
  check "queue warning: shows gh's output" has "set by the merge queue"
}

# A re-run of a queued merge doesn't ask to merge again.
t_queued_not_requested_twice() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/queue-42"
  run 42 staging --no-wait
  run 42 staging --no-wait
  check "queued: still waiting" has "WAITING: #42 is queued to merge"
  check "queued: merge asked for once" test "$(grep -c 'pr merge 42' "$T/gh/calls")" -eq 1
}

# `latest` is resolved again on each run, so a re-run should name the PR.
t_latest_rerun_names_the_pr() {
  setup
  feature 11 development "Newest" '{"updatedAt":"2026-12-01T00:00:00Z"}'
  touch "$T/gh/pending-11"
  run latest staging --yes --no-wait
  check "latest re-run: names the PR" has "run the same command again with #11 in place of latest"
}

t_expect_head() {
  setup
  feature 42 development "Add login"
  run 42 staging --expect-head 0000000
  check "expect-head: a changed PR is refused" has "#42's head is now"
  check "expect-head: nothing merged" no_file "$T/gh/merged"
  run 42 staging --expect-head "$(git --git-dir="$REMOTE" rev-parse --short=12 refs/heads/feature-42)"
  check "expect-head: matching prefix runs" test "$CODE" -eq 0
}

# The no-checks window continues across --no-wait runs.
t_no_wait_window_carries_over() {
  setup
  feature 42 development "Add login"
  echo >"$T/gh/nochecks-42"
  run 42 staging --no-wait
  check "window: first run waits" has "WAITING: #42 has no checks yet"
  sleep 4
  run 42 staging --no-wait
  check "window: later run treats it as none" has "#42: no checks reported after 3s"
}

# Checks that are running finish, then the PR merges.
t_checks_finish() {
  setup
  config '.checks.checksTimeoutSeconds = 30'
  feature 42 development "Add login"
  echo 3 >"$T/gh/pending-42"
  run 42 staging
  check "checks finish: waits" has "#42: waiting for checks to finish"
  check "checks finish: then merges" lands 42 staging
}

# Commit statuses count too, not only check runs.
t_commit_status() {
  setup
  feature 42 development "Add login"
  echo FAILURE >"$T/gh/status-42"
  run 42 staging
  check "commit status: a failing one stops" has "STOPPED: checks did not pass on #42"
  echo PENDING >"$T/gh/status-42"
  run 42 staging
  check "commit status: a pending one is waited on" has "STOPPED: checks on #42 are still running"
  echo SUCCESS >"$T/gh/status-42"
  run 42 staging
  check "commit status: a passing one is fine" lands 42 staging
}

# Auto-merge was already on, and someone pushes while it waits to merge.
t_auto_merge_head_moves() {
  setup
  feature 42 development "Add login"
  touch "$T/gh/automerge-42"
  echo 99 >"$T/gh/queue-42"
  echo MERGE >"$T/gh/queue-method-42"
  echo 4 >"$T/gh/movehead-42"
  run 42 staging
  check "auto-merge: a new head is refused" has "#42's head changed to"
  check "auto-merge: says to turn it off" has "If auto-merge is on, turn it off"
  check "auto-merge: gh merge not called again" not file_has "$T/gh/calls" "pr merge 42"
}

t_json_control_chars() {
  setup
  feature 42 development "Add login"
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" bash "$PROMOTE" 42 staging --json --expect-head "$(printf 'a\bb')" 2>/dev/null)
  check "json: control characters escaped" json_is '.status == "stopped" and (.message | contains("a\bb"))'
}

t_state_dir_unwritable() {
  setup
  feature 42 development "Add login"
  echo >"$T/gh/nochecks-42"
  touch "$T/repo/.git/deploy-skill"
  run 42 staging
  check "state dir: a storage failure stops" has "STOPPED: could not save wait state"
}

t_confirm_required() {
  setup
  feature 42 development "Add login"
  run 42 prod
  check "confirm: refused without --yes" has "STOPPED: prod needs a confirmation"
  check "confirm: nothing merged" no_file "$T/gh/merged"
  run 42 prod --dry-run
  check "confirm: dry run allowed" test "$CODE" -eq 0
  run 42 staging
  check "confirm: not needed for staging" test "$CODE" -eq 0
}

t_latest() {
  setup
  merged_feature 9 development "Old" '{"mergedAt":"2026-01-01T00:00:00Z"}'
  run latest staging
  check "latest: falls back to the last merged PR" has "PR #9 (MERGED, head"
}

t_latest_prefers_newest() {
  setup
  feature 8 development "WIP" '{"updatedAt":"2026-05-01T00:00:00Z"}'
  feature 7 development "Draft" '{"isDraft":true,"updatedAt":"2026-09-01T00:00:00Z"}'
  merged_feature 10 development "Done"
  run latest staging --dry-run
  check "latest: a newer merged PR beats an older open one" has "PR #10 (MERGED, head"
  check "latest: drafts are ignored" hasnt "PR #7"
  feature 11 development "Newest" '{"updatedAt":"2026-12-01T00:00:00Z"}'
  run latest staging
  check "latest: an open pick needs --yes" has "latest is #11 (Newest), which is still open"
  check "latest: nothing merged without --yes" not file_has "$T/gh/merged" "merged 11"
  run latest staging --yes
  check "latest: --yes merges it" file_has "$T/gh/merged" "merged 11"
}

# An open PR from a fork's `development` must not be treated as the promotion.
t_fork_pr_ignored() {
  setup
  merged_feature 42 development "Add login"
  open_pr 77 development staging '{"isCrossRepository":true}'
  run 42 staging
  check "fork: not reused" not file_has "$T/gh/merged" "merged 77"
  check "fork: opens a real promotion" file_has "$T/gh/created" "created 100 development -> staging"
}

# Before the feature merges, every branch above can look up to date. The dry
# run must still show the hops the real run will make.
t_dry_run_matches_real_run() {
  setup
  git --git-dir="$REMOTE" update-ref refs/heads/staging refs/heads/development
  git --git-dir="$REMOTE" update-ref refs/heads/main refs/heads/development
  feature 42 development "Add login"
  run 42 prod --dry-run
  check "dry run: exit 0" test "$CODE" -eq 0
  check "dry run: nothing merged" no_file "$T/gh/merged"
  check "dry run: nothing created" no_file "$T/gh/created"
  check "dry run: development -> staging would open" has "HOP - development -> staging would-open"
  check "dry run: staging -> main would open" has "HOP - staging -> main would-open"
  run 42 prod --yes
  check "dry run: real run does what it said" file_has "$T/gh/created" "staging -> main"
}

t_dry_run_skips_when_nothing_changes() {
  setup
  merged_feature 42 development "Add login"
  git --git-dir="$REMOTE" update-ref refs/heads/staging refs/heads/development
  run 42 staging --dry-run
  check "dry run: skip when already there" has "HOP - development -> staging skipped"
}

# A reused promotion PR whose head GitHub hasn't updated yet.
t_stale_head() {
  setup
  feature 42 development "Add login"
  open_pr 77 development staging
  echo 2 >"$T/gh/stalehead-77"
  run 42 staging
  check "stale head: exit 0" test "$CODE" -eq 0
  check "stale head: merges with the new head pinned" file_has "$T/gh/calls" "pr merge 77 --merge --match-head-commit $(git --git-dir="$REMOTE" rev-parse refs/heads/development)"
  check "stale head: lands" lands 42 staging
}

t_stale_head_timeout() {
  setup
  merged_feature 42 development "Add login"
  open_pr 77 development staging
  echo 99 >"$T/gh/stalehead-77"
  run 42 staging
  check "stale head: gives up" has "#77's head is 0000000000000000000000000000000000000000"
  check "stale head: doesn't merge" not file_has "$T/gh/merged" "merged 77"
}

t_url_other_repo() {
  setup
  feature 42 development "Add login"
  run "https://github.com/someone-else/other/pull/42" staging
  check "url: other repo refused" has "is a PR in github.com/someone-else/other, but this repository is github.com/acme/app"
  run "https://ghe.example.com/acme/app/pull/42" staging
  check "url: same repo name on another host refused" has "is a PR in ghe.example.com/acme/app"
  run "https://github.com/ACME/app/pull/42/files" staging
  check "url: /files suffix and case are fine" test "$CODE" -eq 0
}

t_placeholder_in_title() {
  setup
  feature 42 development 'Fix {env} and {base} $(touch pwned)'
  run 42 staging
  check "title: exit 0" test "$CODE" -eq 0
  check "title: placeholders in a PR title stay as typed" file_has "$T/gh/body-100" 'Includes #42 (Fix {env} and {base} $(touch pwned))'
  check "title: no command ran" no_file "$T/repo/pwned"
}

t_json() {
  setup
  feature 42 development "Add login"
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" "${TEST_BASH:-bash}" "$PROMOTE" 42 staging --json 2>/dev/null)
  check "json: status done" bash -c "printf '%s' '$OUT' | jq -e '.status == \"done\" and .pr == 42 and .environment == \"staging\"' >/dev/null"
  check "json: hops" bash -c "printf '%s' '$OUT' | jq -e '.hops == [{pr:42,head:\"feature\",base:\"development\",result:\"merged\"},{pr:100,head:\"development\",base:\"staging\",result:\"merged\"}]' >/dev/null"
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" FAKE_GH_REMOTE="$REMOTE" "${TEST_BASH:-bash}" "$PROMOTE" 42 nowhere --json 2>/dev/null)
  check "json: stopped" bash -c "printf '%s' '$OUT' | jq -e '.status == \"stopped\" and (.message | startswith(\"unknown environment\"))' >/dev/null"
}

t_config_locations() {
  setup
  mkdir -p "$T/repo/.claude"
  cp "$T/repo/deploy.config.json" "$T/repo/.claude/deploy.config.json"
  run --validate
  check "config: two configs refused" has "found two deploy configs"
  rm "$T/repo/deploy.config.json"
  run --validate
  check "config: .claude/deploy.config.json still read" has "/repo/.claude/deploy.config.json"
}

t_validate() {
  setup
  run --validate
  check "validate: example config is valid" has "OK:"
  v() { echo "$1" >"$T/repo/deploy.config.json"; run --validate; }
  v '{"branches":["main"],"environments":{"prod":{"branch":"main"}},"mergeMethod":"yolo"}'
  check "validate: too few branches" has "at least two entries"
  check "validate: bad merge method" has "mergeMethod must be merge, squash or rebase"
  v '{"branches":["a","b"],"environments":{"x":{"branch":"a"},"y":{"branch":"b","aliases":["X"]}}}'
  check "validate: env on the first branch" has "must be one of the promotion branches: b"
  check "validate: duplicate alias" has "names and aliases must be unique"
  v '{"branches":["a","b"],"environments":{"y":{"branch":"b","aliases":[1]}}}'
  check "validate: non-text alias" has "aliases must be an array of names"
  check "validate: non-text alias is not OK" hasnt "OK:"
  v '{"branches":["a","b"],"environments":{"y":{"branch":"b","aliases":"prod"}}}'
  check "validate: alias string" has "aliases must be an array of names"
  v '{"branches":["a","b"],"environments":{"y":{"branch":"b","confirm":"true"}}}'
  check "validate: confirm as a string" has 'confirm must be true or false (not "true")'
  v '{"branches":["a","b"],"environments":{"y":{"branch":"b"}},"mergeMetod":"squash","checks":{"pollIntervalSeconds":"30"}}'
  check "validate: unknown field" has 'unknown field "mergeMetod"'
  check "validate: bad seconds" has "pollIntervalSeconds must be a number of seconds"
  v '{"branches":["a","b"],"environments":{"y":{"branch":"b"}},"checks":{"settleSeconds":-1}}'
  check "validate: negative settle" has "settleSeconds must be a number of seconds"
  v "$(jq -n '{branches: ["a","b"], environments: {"x\tb": {branch: "b", confirm: true}, y: {branch: "b", aliases: ["p\tq"]}}}')"
  check "validate: tab in an environment name" has "has a control character"
  check "validate: tab in an alias" has "aliases must be an array of names"
  v '{"branches":["a","stag ing"],"environments":{"y":{"branch":"stag ing"}}}'
  check "validate: space in a branch" has 'branch "stag ing" is not a valid branch name'
  v '{"branches":["a","-main"],"environments":{"y":{"branch":"-main"}}}'
  check "validate: leading dash" has 'branch "-main" is not a valid branch name'
  v '{"remote":"--upload-pack=touch pwned","branches":["a","b"],"environments":{"y":{"branch":"b"}}}'
  check "validate: remote injection" has "remote must be a git remote name"
  v '[1]'
  check "validate: not an object" has "the config must be a JSON object"
  echo 'not json' >"$T/repo/deploy.config.json"
  run --validate
  check "validate: bad JSON" has "is not valid JSON"
  rm "$T/repo/deploy.config.json"
  run --describe
  check "no config: explains where it goes" has "no deploy config found"
}

t_describe() {
  setup
  run --describe
  check "describe: flow" has "Flow: feature -> development -> staging -> main"
  check "describe: confirm flag" has "prod -> main  (also: production, live)  [confirm first]"
}

TESTS="t_staging t_prod_alias_and_reuse t_hotfix_starts_midway t_custom_flow_and_templates t_squashed_promotions
  t_failed_checks t_pending_checks t_merge_blocked t_pr_past_target t_unknown_env t_closed_pr
  t_no_checks t_checks_appear_late t_single_branch_clone t_nothing_to_promote t_merge_queue t_merge_queue_stuck
  t_phantom_merge t_late_check t_late_check_passes t_no_wait t_no_wait_queue t_shallow_clone_verifies t_queue_squashes_promotion t_verified_in_json
  t_queue_warning_is_not_queued t_queued_not_requested_twice t_latest_rerun_names_the_pr t_expect_head
  t_no_wait_window_carries_over t_checks_finish t_commit_status t_auto_merge_head_moves t_json_control_chars
  t_state_dir_unwritable t_confirm_required t_latest t_latest_prefers_newest t_fork_pr_ignored
  t_dry_run_matches_real_run t_dry_run_skips_when_nothing_changes t_stale_head t_stale_head_timeout
  t_url_other_repo t_placeholder_in_title t_json t_config_locations t_validate t_describe"
for t in ${ONLY:-$TESTS}; do
  "$t"
done

if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILURES"
  echo
  echo "$PASS passed, $FAIL failed"
  exit 1
fi
echo "$PASS passed"
