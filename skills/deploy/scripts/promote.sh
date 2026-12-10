#!/usr/bin/env bash
# Promote a pull request up a branch chain defined in a config file, e.g.
#   feature -> development -> staging -> main
#
# Usage:
#   promote.sh <pr-number | pr-url | latest> <environment> [--dry-run] [--config FILE]
#   promote.sh --describe [--config FILE]     print the flow
#   promote.sh --validate [--config FILE]     check the config and exit
#
# At each hop it waits for the PR's checks, stops on any failure, and merges.
# Promotion PRs (branch -> next branch) are reused when one is already open,
# and a hop with nothing to promote is skipped.
#
# Output protocol (read by the skill):
#   [HH:MM:SS] ...        progress
#   HOP <pr> <head> -> <base> <merged|skipped|would-merge|would-open>
#   DONE: ...             success, last line
#   STOPPED: ...          failure, on stderr, exit 1
#
# Works with the bash 3.2 that ships with macOS: no associative arrays.
set -uo pipefail

die() { echo "STOPPED: $*" >&2; exit 1; }
log() { echo "[$(date +%H:%M:%S)] $*"; }
usage() {
  die "usage: promote.sh <pr-number|pr-url|latest> <environment> [--dry-run] [--config FILE]
       promote.sh --describe | --validate [--config FILE]"
}

# --- arguments ----------------------------------------------------------------
MODE=promote
DRY_RUN=0
CONFIG="${DEPLOY_CONFIG:-}"
POSITIONAL=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --describe) MODE=describe ;;
    --validate) MODE=validate ;;
    --config) [ $# -ge 2 ] || usage; CONFIG="$2"; shift ;;
    --config=*) CONFIG="${1#--config=}" ;;
    -h | --help) usage ;;
    -*) die "unknown option '$1'" ;;
    *) POSITIONAL+=("$1") ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || die "jq is required (run scripts/check-deps.sh)"

# --- config -------------------------------------------------------------------
find_config() {
  local root
  if [ -n "$CONFIG" ]; then
    [ -f "$CONFIG" ] || die "config file '$CONFIG' not found"
    return
  fi
  root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"
  for candidate in "$root/.claude/deploy.config.json" "$root/deploy.config.json"; do
    if [ -f "$candidate" ]; then CONFIG="$candidate"; return; fi
  done
  die "no deploy config found. Expected $root/.claude/deploy.config.json (see the skill's SKILL.md, 'Set up a flow')"
}
find_config

jq empty "$CONFIG" 2>/dev/null || die "$CONFIG is not valid JSON"

# Every rule the config must satisfy; prints one problem per line.
CONFIG_PROBLEMS=$(jq -r '
  def strs: type == "array" and length > 0 and all(.[]; type == "string" and length > 0);
  (.branches // null) as $b
  | (.environments // null) as $e
  | [
      (if ($b | strs | not) then "branches must be a non-empty array of branch names"
       elif ($b | length) < 2 then "branches needs at least two entries (where PRs land, then where they are promoted)"
       elif ($b | unique | length) != ($b | length) then "branches has duplicates"
       else empty end),
      (if ($e | type) != "object" or ($e | length) == 0 then "environments must map at least one environment name to a branch"
       else empty end),
      (if ($b | strs) and ($e | type) == "object" then
         ($e | to_entries[]
          | if (.value | type) != "object" then "environments.\(.key) must be an object with a \"branch\""
            elif (.value.branch | type) != "string" then "environments.\(.key).branch is missing"
            elif (.value.branch as $br | $b[1:] | any(.[]; . == $br) | not) then
              "environments.\(.key).branch \"\(.value.branch)\" must be one of the promotion branches: \($b[1:] | join(", "))"
            elif (.value.aliases // [] | type) != "array" then "environments.\(.key).aliases must be an array"
            else empty end)
       else empty end),
      (if ($e | type) == "object" then
         ([$e | to_entries[] | .key, (.value.aliases // [])[]] | map(ascii_downcase)) as $names
         | if ($names | unique | length) != ($names | length) then "environment names and aliases must be unique" else empty end
       else empty end),
      (if (.mergeMethod // "merge") | IN("merge", "squash", "rebase") | not then "mergeMethod must be merge, squash or rebase" else empty end),
      (if (.promotionMergeMethod // .mergeMethod // "merge") | IN("merge", "squash", "rebase") | not then "promotionMergeMethod must be merge, squash or rebase" else empty end)
    ]
  | .[]' "$CONFIG")
[ -z "$CONFIG_PROBLEMS" ] || die "invalid config $CONFIG:
$CONFIG_PROBLEMS"

cfg() { jq -r "$1" "$CONFIG"; }

REMOTE=$(cfg '.remote // "origin"')
MERGE_METHOD=$(cfg '.mergeMethod // "merge"')
PROMOTION_MERGE_METHOD=$(cfg '.promotionMergeMethod // .mergeMethod // "merge"')
WAIT_FOR_CHECKS=$(cfg 'if .checks.waitForChecks == false then 0 else 1 end')
NO_CHECKS_TIMEOUT=$(cfg '.checks.noChecksTimeoutSeconds // 180')
POLL_INTERVAL=$(cfg '.checks.pollIntervalSeconds // 30')
REGISTER_DELAY=$(cfg '.checks.registerDelaySeconds // 10')
FIRST_BRANCH=$(cfg '.branches[0]')

branch_at() { jq -r --argjson i "$1" '.branches[$i]' "$CONFIG"; }
branch_index() { jq -r --arg b "$1" '[.branches | to_entries[] | select(.value == $b) | .key][0] // -1' "$CONFIG"; }

if [ "$MODE" = validate ]; then
  echo "OK: $CONFIG"
  exit 0
fi

if [ "$MODE" = describe ]; then
  echo "Config: $CONFIG"
  echo "Flow: feature -> $(cfg '.branches | join(" -> ")')"
  echo "Merge method: $MERGE_METHOD (promotions: $PROMOTION_MERGE_METHOD)"
  echo "Environments:"
  cfg '.environments | to_entries[]
    | "  \(.key) -> \(.value.branch)"
      + (if (.value.aliases // []) | length > 0 then "  (also: \(.value.aliases | join(", ")))" else "" end)
      + (if .value.confirm == true then "  [confirm first]" else "" end)'
  exit 0
fi

[ "${#POSITIONAL[@]}" -eq 2 ] || usage
TARGET_INPUT="${POSITIONAL[0]}"
ENV_INPUT="${POSITIONAL[1]}"

# --- resolve the environment --------------------------------------------------
ENV_LINE=$(jq -r --arg name "$ENV_INPUT" '
  ($name | ascii_downcase) as $n
  | .environments | to_entries[]
  | select((.key | ascii_downcase) == $n or ((.value.aliases // []) | any(.[]; ascii_downcase == $n)))
  | "\(.key)\t\(.value.branch)"' "$CONFIG" | head -1)
[ -n "$ENV_LINE" ] || die "unknown environment '$ENV_INPUT'. Known: $(cfg '[.environments | to_entries[] | .key, (.value.aliases // [])[]] | join(", ")')"
ENV_NAME="${ENV_LINE%%$'\t'*}"
TARGET_BRANCH="${ENV_LINE#*$'\t'}"
TARGET_INDEX=$(branch_index "$TARGET_BRANCH")

# --- resolve the pull request -------------------------------------------------
if [ "$TARGET_INPUT" = "latest" ]; then
  PR=$(gh pr list --base "$FIRST_BRANCH" --author @me --state open --limit 1 \
    --json number --jq '.[0].number // empty')
  [ -n "$PR" ] || PR=$(gh pr list --base "$FIRST_BRANCH" --author @me --state merged \
    --limit 1 --json number --jq '.[0].number // empty')
  [ -n "$PR" ] || die "no PR of yours into $FIRST_BRANCH found"
else
  PR="${TARGET_INPUT##*/}" # a URL: keep what follows the last /
  PR="${PR%%[?#]*}"
  PR="${PR#\#}"
fi
[[ "$PR" =~ ^[0-9]+$ ]] || die "could not read a PR number from '$TARGET_INPUT'"

PR_INFO=$(gh pr view "$PR" --json baseRefName,state,title \
  --jq '[.baseRefName, .state, .title] | @tsv') || die "PR #$PR not found"
IFS=$'\t' read -r BASE STATE TITLE <<<"$PR_INFO"

START_INDEX=$(branch_index "$BASE")
[ "$START_INDEX" -ge 0 ] || die "PR #$PR targets '$BASE', which isn't in the flow ($(cfg '.branches | join(" -> ")'))"
[ "$START_INDEX" -le "$TARGET_INDEX" ] || die "PR #$PR targets '$BASE', which is past $ENV_NAME ($TARGET_BRANCH)"

[ "$DRY_RUN" -eq 1 ] && log "DRY RUN: nothing will be opened or merged"
log "PR #$PR ($STATE): $TITLE -> $ENV_NAME ($TARGET_BRANCH)"

# --- helpers ------------------------------------------------------------------
wait_checks() { # $1 = PR number
  [ "$WAIT_FOR_CHECKS" -eq 1 ] || { log "#$1: not waiting for checks (checks.waitForChecks is false)"; return 0; }
  local waited=0
  while gh pr checks "$1" 2>&1 | grep -q 'no checks reported'; do
    if [ "$waited" -ge "$NO_CHECKS_TIMEOUT" ]; then
      log "#$1: no checks reported after ${NO_CHECKS_TIMEOUT}s, treating as none"
      return 0
    fi
    sleep 15
    waited=$((waited + 15))
  done
  gh pr checks "$1" --watch --interval "$POLL_INTERVAL" >/dev/null 2>&1
  if ! gh pr checks "$1" >/dev/null 2>&1; then
    gh pr checks "$1" >&2
    die "checks failed on #$1"
  fi
  log "#$1: all checks passed"
}

merge() { # $1 = PR number, $2 = method
  gh pr merge "$1" "--$2" || die "merge failed on #$1"
  log "#$1: merged"
}

# Fills {head} {base} {Head} {Base} {pr} {title} {env} in a template.
render() { # $1 = template, $2 = head, $3 = base
  jq -rn --arg t "$1" --arg head "$2" --arg base "$3" --arg pr "$PR" \
    --arg title "$TITLE" --arg env "$ENV_NAME" '
    def cap: if length > 0 then (.[0:1] | ascii_upcase) + .[1:] else . end;
    $t | gsub("\\{head\\}"; $head) | gsub("\\{base\\}"; $base)
       | gsub("\\{Head\\}"; $head | cap) | gsub("\\{Base\\}"; $base | cap)
       | gsub("\\{pr\\}"; $pr) | gsub("\\{title\\}"; $title) | gsub("\\{env\\}"; $env)'
}

promote() { # $1 = head, $2 = base
  local head="$1" base="$2" pr title_t body_t
  pr=$(gh pr list --base "$base" --head "$head" --state open --json number --jq '.[0].number // empty')
  if [ -z "$pr" ]; then
    git fetch -q "$REMOTE" "$base" "$head" || die "could not fetch $base and $head from $REMOTE"
    if [ -z "$(git rev-list "$REMOTE/$base..$REMOTE/$head")" ]; then
      log "$head -> $base: nothing to promote, skipping"
      echo "HOP - $head -> $base skipped"
      return 0
    fi
    title_t=$(jq -r --arg b "$base" '.promotionPr.titles[$b] // .promotionPr.title // "{Head}"' "$CONFIG")
    body_t=$(cfg '.promotionPr.body // "Promote `{head}` to `{base}`. Includes #{pr} ({title})."')
    if [ "$DRY_RUN" -eq 1 ]; then
      log "would open a $head -> $base PR titled \"$(render "$title_t" "$head" "$base")\" and merge it with --$PROMOTION_MERGE_METHOD"
      echo "HOP - $head -> $base would-open"
      return 0
    fi
    pr=$(gh pr create --base "$base" --head "$head" \
      --title "$(render "$title_t" "$head" "$base")" \
      --body "$(render "$body_t" "$head" "$base")" | grep -o '[0-9]*$') ||
      die "could not open a $head -> $base PR"
    log "Opened #$pr ($head -> $base)"
    sleep "$REGISTER_DELAY" # give CI a moment to register
  else
    log "Reusing open #$pr ($head -> $base)"
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "HOP $pr $head -> $base would-merge"
    return 0
  fi
  wait_checks "$pr"
  merge "$pr" "$PROMOTION_MERGE_METHOD"
  echo "HOP $pr $head -> $base merged"
}

# --- run the chain ------------------------------------------------------------
case "$STATE" in
  OPEN)
    if [ "$DRY_RUN" -eq 1 ]; then
      log "would wait for #$PR's checks and merge it into $BASE with --$MERGE_METHOD"
      echo "HOP $PR feature -> $BASE would-merge"
    else
      wait_checks "$PR"
      merge "$PR" "$MERGE_METHOD"
      echo "HOP $PR feature -> $BASE merged"
    fi
    ;;
  MERGED)
    log "#$PR already merged into $BASE"
    echo "HOP $PR feature -> $BASE skipped"
    ;;
  *) die "PR #$PR is $STATE" ;;
esac

i="$START_INDEX"
while [ "$i" -lt "$TARGET_INDEX" ]; do
  promote "$(branch_at "$i")" "$(branch_at $((i + 1)))"
  i=$((i + 1))
done

if [ "$DRY_RUN" -eq 1 ]; then
  echo "DONE: dry run, #$PR would reach $ENV_NAME ($TARGET_BRANCH)"
else
  echo "DONE: #$PR is on $ENV_NAME ($TARGET_BRANCH)"
fi
