#!/usr/bin/env bash
# Exercises install.sh from this checkout into temporary projects and a fake HOME.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); }
no() { FAIL=$((FAIL + 1)); echo "--- FAIL: $1"; [ -n "${2:-}" ] && echo "$2"; }

# A project whose remote has develop, qa and main.
git init -q --bare "$WORK/remote.git"
git init -q "$WORK/app"
(
  cd "$WORK/app" || exit 1
  git config user.email t@example.com; git config user.name test
  git checkout -q -b main; echo 1 >f; git add f; git commit -qm one
  git remote add origin "$WORK/remote.git"
  git push -q origin main main:develop main:qa
)

OUT=$(HOME="$WORK/home" bash "$ROOT/install.sh" --project "$WORK/app" 2>&1)
[ -f "$WORK/app/.claude/skills/deploy/SKILL.md" ] && ok || no "project install: SKILL.md" "$OUT"
[ -x "$WORK/app/.claude/skills/deploy/scripts/promote.sh" ] && ok || no "project install: executable scripts" "$OUT"
jq -e '.branches == ["develop","qa","main"]' "$WORK/app/.claude/deploy.config.json" >/dev/null 2>&1 && ok || no "project install: config from remote branches" "$OUT"
jq -e '.environments.prod.branch == "main" and .environments.prod.confirm == true and .environments.qa.branch == "qa"' \
  "$WORK/app/.claude/deploy.config.json" >/dev/null 2>&1 && ok || no "project install: environments" "$OUT"
echo "$OUT" | grep -q "Flow: feature -> develop -> qa -> main" && ok || no "project install: describes the flow" "$OUT"

OUT=$(HOME="$WORK/home" bash "$ROOT/install.sh" --project "$WORK/app" 2>&1)
[ $? -ne 0 ] && echo "$OUT" | grep -q "already exists" && ok || no "reinstall without --force is refused" "$OUT"

echo '{"custom":true}' >"$WORK/app/.claude/deploy.config.json"
OUT=$(HOME="$WORK/home" bash "$ROOT/install.sh" --project "$WORK/app" --force 2>&1)
jq -e '.custom == true' "$WORK/app/.claude/deploy.config.json" >/dev/null && ok || no "--force keeps an existing config" "$OUT"

OUT=$(HOME="$WORK/home" bash "$ROOT/install.sh" --project "$WORK/app" --name ship --no-config 2>&1)
grep -q '^name: ship$' "$WORK/app/.claude/skills/ship/SKILL.md" 2>/dev/null && ok || no "--name renames the skill" "$OUT"

OUT=$(cd "$WORK" && HOME="$WORK/home" bash "$ROOT/install.sh" --user 2>&1)
[ -f "$WORK/home/.claude/skills/deploy/SKILL.md" ] && ok || no "user install" "$OUT"

OUT=$(HOME="$WORK/home" bash "$ROOT/install.sh" --name Bad_Name 2>&1)
[ $? -ne 0 ] && ok || no "rejects an invalid name" "$OUT"

[ "$FAIL" -eq 0 ] && { echo "$PASS passed"; exit 0; }
echo "$PASS passed, $FAIL failed"; exit 1
