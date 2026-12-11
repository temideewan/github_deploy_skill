#!/usr/bin/env bash
# Exercises install.sh from this checkout into temporary projects and a fake HOME.
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS + 1)); }
no() { FAIL=$((FAIL + 1)); echo "--- FAIL: $1"; [ -n "${2:-}" ] && echo "$2"; }
inst() { HOME="$WORK/home" bash "$ROOT/install.sh" "$@" 2>&1; }

# project <dir> <branch...>: a repository whose remote has these branches.
project() {
  local dir="$1"; shift
  git init -q --bare "$dir.git"
  git init -q "$dir"
  (
    cd "$dir" || exit 1
    git config user.email t@example.com; git config user.name test
    git checkout -q -b first; echo 1 >f; git add f; git commit -qm one
    git remote add origin "$dir.git"
    for b in "$@"; do git push -q origin "first:$b"; done
  )
}

# --- Claude Code, the default ----------------------------------------------------
project "$WORK/app" main develop qa
OUT=$(inst --project "$WORK/app")
[ -f "$WORK/app/.claude/skills/deploy/SKILL.md" ] && ok || no "project install: SKILL.md" "$OUT"
[ -x "$WORK/app/.claude/skills/deploy/scripts/promote.sh" ] && ok || no "project install: executable scripts" "$OUT"
jq -e '.branches == ["develop","qa","main"]' "$WORK/app/deploy.config.json" >/dev/null 2>&1 && ok || no "project install: config from remote branches" "$OUT"
jq -e '.environments.prod.branch == "main" and .environments.prod.confirm == true and .environments.qa.branch == "qa"' \
  "$WORK/app/deploy.config.json" >/dev/null 2>&1 && ok || no "project install: environments" "$OUT"
echo "$OUT" | grep -q "Flow: feature -> develop -> qa -> main" && ok || no "project install: describes the flow" "$OUT"

OUT=$(inst --project "$WORK/app")
[ $? -ne 0 ] && echo "$OUT" | grep -q "already exists" && ok || no "reinstall without --force is refused" "$OUT"

echo '{"custom":true}' >"$WORK/app/deploy.config.json"
OUT=$(inst --project "$WORK/app" --force)
jq -e '.custom == true' "$WORK/app/deploy.config.json" >/dev/null && ok || no "--force keeps an existing config" "$OUT"

OUT=$(inst --project "$WORK/app" --name ship --no-config)
grep -q '^name: ship$' "$WORK/app/.claude/skills/ship/SKILL.md" 2>/dev/null && ok || no "--name renames the skill" "$OUT"

OUT=$(cd "$WORK" && inst --user)
[ -f "$WORK/home/.claude/skills/deploy/SKILL.md" ] && ok || no "user install" "$OUT"

OUT=$(inst --name Bad_Name)
[ $? -ne 0 ] && ok || no "rejects an invalid name" "$OUT"

# An older install's config in .claude/ is kept and used.
project "$WORK/old" main develop
mkdir -p "$WORK/old/.claude"
cp "$ROOT/skills/deploy/deploy.config.example.json" "$WORK/old/.claude/deploy.config.json"
OUT=$(inst --project "$WORK/old")
[ ! -f "$WORK/old/deploy.config.json" ] && echo "$OUT" | grep -q "Keeping the existing .*/.claude/deploy.config.json" && ok ||
  no "keeps a .claude/deploy.config.json" "$OUT"

# --- other agents ------------------------------------------------------------------
project "$WORK/multi" main staging development
OUT=$(inst --project "$WORK/multi" --agent codex,gemini,cursor,copilot,agents)
for d in .agents/skills .gemini/skills .cursor/skills .github/skills; do
  [ -f "$WORK/multi/$d/deploy/SKILL.md" ] && ok || no "--agent: installs into $d" "$OUT"
done
[ ! -e "$WORK/multi/.claude" ] && ok || no "--agent without claude: no .claude folder" "$OUT"
[ "$(echo "$OUT" | grep -c 'Installed the skill to .*/.agents/skills/deploy')" -eq 1 ] && ok || no "--agent: codex and agents share one folder" "$OUT"

OUT=$(cd "$WORK" && inst --user --agent copilot,gemini)
[ -f "$WORK/home/.copilot/skills/deploy/SKILL.md" ] && [ -f "$WORK/home/.gemini/skills/deploy/SKILL.md" ] && ok ||
  no "--user --agent: home folders" "$OUT"

OUT=$(inst --project "$WORK/multi" --agent nope)
[ $? -ne 0 ] && echo "$OUT" | grep -q "unknown agent 'nope'" && ok || no "--agent: unknown agent refused" "$OUT"

# AGENTS.md, for agents without skills; re-running replaces the section.
echo "# Project notes" >"$WORK/multi/AGENTS.md"
OUT=$(inst --project "$WORK/multi" --agent agents-md --force)
grep -q '.agents/skills/deploy/SKILL.md' "$WORK/multi/AGENTS.md" && grep -q '^# Project notes' "$WORK/multi/AGENTS.md" && ok ||
  no "agents-md: adds a section and keeps the file" "$OUT$(cat "$WORK/multi/AGENTS.md")"
# Re-running (here with a stale path in the section) replaces it.
sed -i.bak 's#\.agents/skills/deploy#stale/path#g' "$WORK/multi/AGENTS.md" && rm -f "$WORK/multi/AGENTS.md.bak"
OUT=$(inst --project "$WORK/multi" --agent agents-md --force)
[ "$(grep -c 'deploy skill: start' "$WORK/multi/AGENTS.md")" -eq 1 ] && ! grep -q 'stale/path' "$WORK/multi/AGENTS.md" &&
  grep -q '.agents/skills/deploy/SKILL.md' "$WORK/multi/AGENTS.md" && ! echo "$OUT" | grep -q 'awk:' && ok ||
  no "agents-md: re-run replaces the section" "$OUT$(cat "$WORK/multi/AGENTS.md")"

# A start marker without an end marker: refuse, and leave the file alone.
printf '# Notes\n<!-- deploy skill: start -->\nold\n## Keep me\n' >"$WORK/multi/AGENTS.md"
cp "$WORK/multi/AGENTS.md" "$WORK/agents-before.md"
OUT=$(inst --project "$WORK/multi" --agent agents-md --force)
[ $? -ne 0 ] && echo "$OUT" | grep -q "incomplete deploy section" && cmp -s "$WORK/multi/AGENTS.md" "$WORK/agents-before.md" && ok ||
  no "agents-md: a broken section is refused, file untouched" "$OUT"

# CRLF line endings: the existing section is found and replaced.
printf '# Notes\r\n<!-- deploy skill: start -->\r\nsee old/path\r\n<!-- deploy skill: end -->\r\n## Keep me\r\n' >"$WORK/multi/AGENTS.md"
OUT=$(inst --project "$WORK/multi" --agent agents-md --force)
! grep -q 'old/path' "$WORK/multi/AGENTS.md" && grep -q 'Keep me' "$WORK/multi/AGENTS.md" &&
  [ "$(tr -d '\r' <"$WORK/multi/AGENTS.md" | grep -c 'deploy skill: start')" -eq 1 ] && ok ||
  no "agents-md: CRLF section replaced" "$OUT$(cat "$WORK/multi/AGENTS.md")"

# --- branch detection ----------------------------------------------------------------
project "$WORK/mm" main master develop
OUT=$(inst --project "$WORK/mm" --agent agents)
jq -e '.branches == ["develop","main"] and .environments.prod.branch == "main"' "$WORK/mm/deploy.config.json" >/dev/null 2>&1 && ok ||
  no "main and master: uses main" "$OUT"

project "$WORK/solo" main
OUT=$(inst --project "$WORK/solo" --agent agents)
echo "$OUT" | grep -q "WARNING: these branches don't exist on origin: development staging" && ok ||
  no "only main: warns that the example's branches are missing" "$OUT"

project "$WORK/up2" develop production
(cd "$WORK/up2" && git remote rename origin upstream)
OUT=$(inst --project "$WORK/up2" --agent agents --remote upstream)
jq -e '.remote == "upstream" and .branches == ["develop","production"] and .environments.prod.aliases == ["live"]' "$WORK/up2/deploy.config.json" >/dev/null 2>&1 && ok ||
  no "--remote: reads branches from that remote" "$OUT$(cat "$WORK/up2/deploy.config.json")"

# --- refusals ------------------------------------------------------------------------
mkdir -p "$WORK/notgit"
OUT=$(inst --project "$WORK/notgit")
[ $? -ne 0 ] && echo "$OUT" | grep -q "is not a git repository" && [ ! -e "$WORK/notgit/.claude" ] && [ ! -e "$WORK/notgit/deploy.config.json" ] && ok ||
  no "--project on a non-git directory is refused before writing anything" "$OUT"

OUT=$(bash -s -- --help <"$ROOT/install.sh" 2>&1)
echo "$OUT" | grep -q -- "--agent LIST" && ok || no "--help works when piped (curl | bash -s -- --help)" "$OUT"

[ "$FAIL" -eq 0 ] && { echo "$PASS passed"; exit 0; }
echo "$PASS passed, $FAIL failed"; exit 1
