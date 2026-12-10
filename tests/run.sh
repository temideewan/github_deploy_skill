#!/usr/bin/env bash
# Runs promote.sh against a fake `gh` (tests/fake-gh) and a local git remote.
# No network, no GitHub. Usage: bash tests/run.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
PROMOTE="$ROOT/skills/deploy/scripts/promote.sh"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILURES=""

# --- fixtures -----------------------------------------------------------------
# A remote where development is ahead of staging, and staging ahead of main.
make_repo() {
  local remote="$WORK/remote.git" seed="$WORK/seed"
  git init -q --bare "$remote"
  git init -q "$seed"
  (
    cd "$seed" || exit 1
    git config user.email t@example.com
    git config user.name test
    git checkout -q -b main
    echo 1 >f && git add f && git commit -qm one
    git checkout -q -b staging && echo 2 >f && git commit -qam two
    git checkout -q -b development && echo 3 >f && git commit -qam three
    git remote add origin "$remote"
    git push -q origin main staging development
  )
}
make_repo

# Fresh fake-gh state, a clone of the remote, and the default config.
setup() {
  T="$WORK/t$((PASS + FAIL))"
  mkdir -p "$T/gh" "$T/bin"
  cp "$ROOT/tests/fake-gh" "$T/bin/gh"
  git clone -q "$WORK/remote.git" "$T/repo" 2>/dev/null
  mkdir -p "$T/repo/.claude"
  jq '.checks.registerDelaySeconds = 0 | .checks.pollIntervalSeconds = 1' \
    "$ROOT/skills/deploy/deploy.config.example.json" >"$T/repo/.claude/deploy.config.json"
}

run() { # runs promote.sh in the clone; sets OUT and CODE
  OUT=$(cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_GH_DIR="$T/gh" bash "$PROMOTE" "$@" 2>&1)
  CODE=$?
}

pr() { printf '%s\t%s\t%s\n' "$2" "$3" "$4" >"$T/gh/pr-$1"; } # pr <n> <base> <state> <title>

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

# --- tests ----------------------------------------------------------------------
t_staging() {
  setup
  pr 42 development OPEN "Add login"
  run 42 staging
  check "staging: exit 0" test "$CODE" -eq 0
  check "staging: merges the feature PR" file_has "$T/gh/merged" "merged 42 --merge"
  check "staging: opens development -> staging titled Development" file_has "$T/gh/created" "created 100 development -> staging title=Development"
  check "staging: merges the promotion" file_has "$T/gh/merged" "merged 100 --merge"
  check "staging: stops at staging" hasnt "-> main"
  check "staging: reports DONE" has "DONE: #42 is on staging (staging)"
  check "staging: HOP lines" has "HOP 100 development -> staging merged"
}

t_prod_alias_and_reuse() {
  setup
  pr 42 development MERGED "Add login"
  echo 77 >"$T/gh/open-staging-development"
  run "https://github.com/acme/app/pull/42" Production
  check "prod: exit 0" test "$CODE" -eq 0
  check "prod: already-merged feature is skipped" has "HOP 42 feature -> development skipped"
  check "prod: reuses the open development -> staging PR" file_has "$T/gh/merged" "merged 77 --merge"
  check "prod: opens staging -> main titled Staging" file_has "$T/gh/created" "created 100 staging -> main title=Staging"
  check "prod: doesn't open a second development -> staging PR" bash -c "! grep -q 'development -> staging' '$T/gh/created'"
  check "prod: DONE on prod" has "DONE: #42 is on prod (main)"
}

t_failed_checks() {
  setup
  pr 42 development OPEN "Add login"
  touch "$T/gh/fail-42"
  run 42 staging
  check "failed checks: exit 1" test "$CODE" -eq 1
  check "failed checks: STOPPED" has "STOPPED: checks failed on #42"
  check "failed checks: nothing merged" no_file "$T/gh/merged"
}

t_merge_blocked() {
  setup
  pr 42 development OPEN "Add login"
  touch "$T/gh/mergefail-100"
  run 42 staging
  check "merge blocked: STOPPED on the promotion" has "STOPPED: merge failed on #100"
}

t_nothing_to_promote() {
  setup
  (cd "$T/repo" && git push -q origin origin/development:refs/heads/staging --force) 2>/dev/null
  pr 42 development OPEN "Add login"
  run 42 staging
  check "nothing to promote: exit 0" test "$CODE" -eq 0
  check "nothing to promote: hop skipped" has "HOP - development -> staging skipped"
  check "nothing to promote: no PR opened" no_file "$T/gh/created"
  # restore the remote for later tests
  (cd "$T/repo" && git push -q origin "$(git rev-parse origin/development)~1:refs/heads/staging" --force) 2>/dev/null
}

t_hotfix_starts_midway() {
  setup
  pr 50 staging OPEN "Hotfix"
  run 50 prod
  check "hotfix: merges into staging" file_has "$T/gh/merged" "merged 50 --merge"
  check "hotfix: no development -> staging hop" hasnt "development -> staging"
  check "hotfix: promotes staging -> main" file_has "$T/gh/created" "staging -> main"
}

t_pr_past_target() {
  setup
  pr 51 main OPEN "Into main"
  run 51 staging
  check "past target: refused" has "which is past staging"
}

t_unknown_env() {
  setup
  pr 42 development OPEN "x"
  run 42 qa
  check "unknown env: lists known ones" has "unknown environment 'qa'. Known: staging, stage, prod, production, live"
}

t_dry_run() {
  setup
  pr 42 development OPEN "Add login"
  run 42 prod --dry-run
  check "dry run: exit 0" test "$CODE" -eq 0
  check "dry run: nothing merged" no_file "$T/gh/merged"
  check "dry run: nothing created" no_file "$T/gh/created"
  check "dry run: describes both hops" has "HOP - staging -> main would-open"
}

t_latest() {
  setup
  echo 9 >"$T/gh/latest-merged-development"
  pr 9 development MERGED "Old"
  run latest staging
  check "latest: falls back to the last merged PR" has "PR #9 (MERGED)"
}

t_custom_flow_and_templates() {
  setup
  cat >"$T/repo/.claude/deploy.config.json" <<'JSON'
{
  "branches": ["development", "staging", "main"],
  "environments": { "live": { "branch": "main" } },
  "mergeMethod": "squash",
  "promotionMergeMethod": "merge",
  "promotionPr": { "title": "Promote {head} to {Base}", "titles": { "main": "Release #{pr} to {env}" } },
  "checks": { "registerDelaySeconds": 0, "waitForChecks": false }
}
JSON
  pr 42 development OPEN "Add login"
  run 42 live
  check "custom: squash for the feature PR" file_has "$T/gh/merged" "merged 42 --squash"
  check "custom: merge for promotions" file_has "$T/gh/merged" "merged 100 --merge"
  check "custom: title template" file_has "$T/gh/created" "title=Promote development to Staging"
  check "custom: per-branch title" file_has "$T/gh/created" "title=Release #42 to live"
  check "custom: no checks called" bash -c "! grep -q 'pr checks' '$T/gh/calls'"
}

t_validate() {
  setup
  run --validate
  check "validate: example config is valid" has "OK:"
  echo '{"branches":["main"],"environments":{"prod":{"branch":"main"}},"mergeMethod":"yolo"}' >"$T/repo/.claude/deploy.config.json"
  run --validate
  check "validate: too few branches" has "at least two entries"
  check "validate: bad merge method" has "mergeMethod must be merge, squash or rebase"
  echo '{"branches":["a","b"],"environments":{"x":{"branch":"a"},"y":{"branch":"b","aliases":["X"]}}}' >"$T/repo/.claude/deploy.config.json"
  run --validate
  check "validate: env on the first branch" has "must be one of the promotion branches: b"
  check "validate: duplicate alias" has "names and aliases must be unique"
  echo 'not json' >"$T/repo/.claude/deploy.config.json"
  run --validate
  check "validate: bad JSON" has "is not valid JSON"
  rm "$T/repo/.claude/deploy.config.json"
  run --describe
  check "no config: explains where it goes" has "no deploy config found"
}

t_describe() {
  setup
  run --describe
  check "describe: flow" has "Flow: feature -> development -> staging -> main"
  check "describe: confirm flag" has "prod -> main  (also: production, live)  [confirm first]"
}

for t in t_staging t_prod_alias_and_reuse t_failed_checks t_merge_blocked t_nothing_to_promote \
  t_hotfix_starts_midway t_pr_past_target t_unknown_env t_dry_run t_latest \
  t_custom_flow_and_templates t_validate t_describe; do
  "$t"
done

if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILURES"
  echo
  echo "$PASS passed, $FAIL failed"
  exit 1
fi
echo "$PASS passed"
