#!/usr/bin/env bash
# Promote a pull request up a branch chain defined in a config file, e.g.
#   feature -> development -> staging -> main
#
# Usage:
#   promote.sh <pr-number | pr-url | latest> <environment> [options]
#   promote.sh --describe [--config FILE]     print the flow
#   promote.sh --validate [--config FILE]     check the config and exit
#
# Options:
#   --dry-run        print what would happen; open and merge nothing
#   --yes            confirm a deploy that needs it: an environment marked
#                    "confirm", or `latest` when it picks a PR that isn't merged
#   --json           print one JSON object on stdout at the end (progress goes
#                    to stderr)
#   --expect-head SHA
#                    stop unless the PR's head commit starts with SHA (as shown
#                    by --dry-run), so a confirmation covers the code it saw
#   --no-wait        don't block on CI or a merge queue: do what can be done
#                    now, then exit 3 with WAITING. Run the same command again
#                    later to continue. For callers with a time limit.
#   --config FILE    use this config file
#
# At each hop it waits for the PR's checks, stops on any failure, merges, and
# checks the merge really happened (a merge queue or auto-merge can delay it).
# At the end it checks that the feature PR's merge commit is on the target
# branch. Promotion PRs (branch -> next branch) are reused when one is open,
# and a hop with nothing to promote is skipped. Running the same command again
# after an interruption picks up where it stopped.
#
# Output (text mode):
#   [HH:MM:SS] ...        progress
#   HOP <pr|-> <head> -> <base> <merged|skipped|would-merge|would-open>
#   DONE: ...             success, last line, exit 0
#   STOPPED: ...          failure, on stderr, exit 1
#   WAITING: ...          --no-wait only: not finished yet, on stderr, exit 3
#
# Works with the bash 3.2 that ships with macOS: no associative arrays.
set -uo pipefail

MODE=promote
DRY_RUN=0
YES=0
JSON=0
NO_WAIT=0
EXPECT_HEAD=""
VERIFIED=""
CONFIG="${DEPLOY_CONFIG:-}"
POSITIONAL=()
HOPS="" # one "pr<TAB>head<TAB>base<TAB>result" line per hop

json_str() { # a JSON string
  if command -v jq >/dev/null 2>&1; then
    jq -n --arg s "$1" '$s' | tr -d '\n'
    return
  fi
  local s="$1"
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}
  printf '"%s"' "$(printf '%s' "$s" | LC_ALL=C tr -d '\000-\037\177')"
}

# Prints the --json result. $1 = status, $2 = message.
emit_json() {
  local hops="[]" pr=null
  [[ "${PR:-}" =~ ^[0-9]+$ ]] && pr="$PR"
  if [ -n "$HOPS" ] && command -v jq >/dev/null 2>&1; then
    hops=$(printf '%s' "$HOPS" | jq -R 'split("\t") | {pr: (if .[0] == "-" then null else (.[0] | tonumber) end), head: .[1], base: .[2], result: .[3]}' | jq -s -c .)
  fi
  printf '{"status":%s,"message":%s,"pr":%s,"head":%s,"environment":%s,"branch":%s,"dryRun":%s,"verified":%s,"hops":%s}\n' \
    "$(json_str "$1")" "$(json_str "$2")" "$pr" "$(json_str "${PR_HEAD:-}")" "$(json_str "${ENV_NAME:-}")" \
    "$(json_str "${TARGET_BRANCH:-}")" "$([ "$DRY_RUN" -eq 1 ] && echo true || echo false)" "${VERIFIED:-null}" "$hops"
}

die() {
  echo "STOPPED: $*" >&2
  [ "$JSON" -eq 1 ] && emit_json stopped "$*"
  exit 1
}
log() { if [ "$JSON" -eq 1 ]; then echo "[$(date +%H:%M:%S)] $*" >&2; else echo "[$(date +%H:%M:%S)] $*"; fi; }
hop() { # $1 = pr or -, $2 = head, $3 = base, $4 = result
  HOPS="$HOPS$1	$2	$3	$4
"
  if [ "$JSON" -eq 1 ]; then echo "HOP $1 $2 -> $3 $4" >&2; else echo "HOP $1 $2 -> $3 $4"; fi
}
usage() {
  die "usage: promote.sh <pr-number|pr-url|latest> <environment> [--dry-run] [--yes] [--json] [--no-wait] [--expect-head SHA] [--config FILE]
       promote.sh --describe | --validate [--config FILE]"
}

# --- arguments ----------------------------------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --yes) YES=1 ;;
    --json) JSON=1 ;;
    --no-wait) NO_WAIT=1 ;;
    --expect-head) [ $# -ge 2 ] || usage; EXPECT_HEAD="$2"; shift ;;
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
  local root found=""
  if [ -n "$CONFIG" ]; then
    [ -f "$CONFIG" ] || die "config file '$CONFIG' not found"
    return
  fi
  root=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"
  for candidate in "$root/deploy.config.json" "$root/.claude/deploy.config.json"; do
    if [ -f "$candidate" ]; then
      [ -z "$found" ] || die "found two deploy configs, $found and $candidate. Keep one."
      found="$candidate"
    fi
  done
  [ -n "$found" ] || die "no deploy config found. Expected $root/deploy.config.json (see the skill's SKILL.md, 'Set up a flow')"
  CONFIG="$found"
}
find_config

jq empty "$CONFIG" 2>/dev/null || die "$CONFIG is not valid JSON"

# Every rule the config must satisfy; prints one problem per line.
CONFIG_PROBLEMS=$(jq -r '
  def str: type == "string" and length > 0;
  def strs: type == "array" and length > 0 and all(.[]; str);
  def unknown($allowed): if type == "object" then keys - $allowed else [] end;
  def clean: test("[[:cntrl:]]") | not;
  def ref_ok: str and (startswith("-") | not) and clean;
  def seconds($name): if . == null or (type == "number" and . >= 0) then empty else "checks.\($name) must be a number of seconds, 0 or more" end;
  if type != "object" then "the config must be a JSON object" else
  (.branches // null) as $b
  | (.environments // null) as $e
  | [
      (unknown(["version", "remote", "branches", "environments", "mergeMethod", "promotionMergeMethod", "promotionPr", "checks", "$schema"])[]
        | "unknown field \"\(.)\""),
      (if .version == null or .version == 1 then empty else "version must be 1" end),
      (if .remote == null or ((.remote | type) == "string" and (.remote | test("^[A-Za-z0-9][A-Za-z0-9._-]*$"))) then empty
       else "remote must be a git remote name (letters, digits, \".\", \"_\" and \"-\")" end),
      (if ($b | strs | not) then "branches must be a non-empty array of branch names"
       elif ($b | length) < 2 then "branches needs at least two entries (where PRs land, then where they are promoted)"
       elif ($b | unique | length) != ($b | length) then "branches has duplicates"
       else ($b[] | select(ref_ok | not) | "branch \"\(.)\" is not a valid branch name") end),
      (if ($e | type) != "object" or ($e | length) == 0 then "environments must map at least one environment name to a branch"
       else ($e | keys[] | select(clean | not) | "environment name \(tojson) has a control character (such as a tab)") end),
      (if ($e | type) == "object" then
         ($e | to_entries[]
          | .key as $k
          | if (.value | type) != "object" then "environments.\($k) must be an object with a \"branch\""
            else
              (.value | unknown(["branch", "aliases", "confirm"])[] | "environments.\($k): unknown field \"\(.)\""),
              (if (.value.branch | type) != "string" then "environments.\($k).branch is missing"
               elif ($b | strs) and (.value.branch as $br | $b[1:] | any(.[]; . == $br) | not) then
                 "environments.\($k).branch \"\(.value.branch)\" must be one of the promotion branches: \($b[1:] | join(", "))"
               else empty end),
              (if .value.aliases == null or (.value.aliases | type == "array" and all(.[]; str and clean)) then empty
               else "environments.\($k).aliases must be an array of names" end),
              (if .value.confirm == null or (.value.confirm | type) == "boolean" then empty
               else "environments.\($k).confirm must be true or false (not \(.value.confirm | tojson))" end)
            end)
       else empty end),
      (if ($e | type) == "object" and ($e | all(.[]; type == "object" and (.aliases == null or (.aliases | type == "array" and all(.[]; str)))))
       then
         ([$e | to_entries[] | .key, (.value.aliases // [])[]] | map(ascii_downcase)) as $names
         | if ($names | unique | length) != ($names | length) then "environment names and aliases must be unique" else empty end
       else empty end),
      (if .mergeMethod == null or (.mergeMethod | IN("merge", "squash", "rebase")) then empty else "mergeMethod must be merge, squash or rebase" end),
      (if .promotionMergeMethod == null or (.promotionMergeMethod | IN("merge", "squash", "rebase")) then empty else "promotionMergeMethod must be merge, squash or rebase" end),
      (if .promotionPr == null then empty
       elif (.promotionPr | type) != "object" then "promotionPr must be an object"
       else
         (.promotionPr | unknown(["title", "titles", "body"])[] | "promotionPr: unknown field \"\(.)\""),
         (if .promotionPr.title == null or (.promotionPr.title | str) then empty else "promotionPr.title must be text" end),
         (if .promotionPr.body == null or (.promotionPr.body | str) then empty else "promotionPr.body must be text" end),
         (if .promotionPr.titles == null or (.promotionPr.titles | type == "object" and all(.[]; str)) then empty
          else "promotionPr.titles must map branch names to titles" end)
       end),
      (if .checks == null then empty
       elif (.checks | type) != "object" then "checks must be an object"
       else
         (.checks | unknown(["waitForChecks", "noChecksTimeoutSeconds", "pollIntervalSeconds", "registerDelaySeconds", "mergeTimeoutSeconds", "headSyncTimeoutSeconds", "settleSeconds", "checksTimeoutSeconds"])[]
           | "checks: unknown field \"\(.)\""),
         (if .checks.waitForChecks == null or (.checks.waitForChecks | type) == "boolean" then empty else "checks.waitForChecks must be true or false" end),
         (.checks.noChecksTimeoutSeconds | seconds("noChecksTimeoutSeconds")),
         (.checks.registerDelaySeconds | seconds("registerDelaySeconds")),
         (.checks.mergeTimeoutSeconds | seconds("mergeTimeoutSeconds")),
         (.checks.headSyncTimeoutSeconds | seconds("headSyncTimeoutSeconds")),
         (.checks.settleSeconds | seconds("settleSeconds")),
         (.checks.checksTimeoutSeconds | seconds("checksTimeoutSeconds")),
         (if .checks.pollIntervalSeconds == null or (.checks.pollIntervalSeconds | type == "number" and . >= 1) then empty
          else "checks.pollIntervalSeconds must be a number of seconds, 1 or more" end)
       end)
    ]
  | .[]
  end' "$CONFIG" 2>&1) || die "could not check $CONFIG: $CONFIG_PROBLEMS"

# Branch names git itself would reject.
if [ -z "$CONFIG_PROBLEMS" ]; then
  while IFS= read -r b; do
    git check-ref-format --branch "$b" >/dev/null 2>&1 ||
      CONFIG_PROBLEMS="${CONFIG_PROBLEMS:+$CONFIG_PROBLEMS
}branch \"$b\" is not a valid branch name"
  done < <(jq -r '.branches[]' "$CONFIG")
fi
[ -z "$CONFIG_PROBLEMS" ] || die "invalid config $CONFIG:
$CONFIG_PROBLEMS"

cfg() { jq -r "$1" "$CONFIG"; }

REMOTE=$(cfg '.remote // "origin"')
MERGE_METHOD=$(cfg '.mergeMethod // "merge"')
PROMOTION_MERGE_METHOD=$(cfg '.promotionMergeMethod // .mergeMethod // "merge"')
WAIT_FOR_CHECKS=$(cfg 'if .checks.waitForChecks == false then 0 else 1 end')
NO_CHECKS_TIMEOUT=$(cfg '.checks.noChecksTimeoutSeconds // 180 | floor')
POLL_INTERVAL=$(cfg '.checks.pollIntervalSeconds // 30 | floor')
REGISTER_DELAY=$(cfg '.checks.registerDelaySeconds // 10 | floor')
MERGE_TIMEOUT=$(cfg '.checks.mergeTimeoutSeconds // 3600 | floor')
HEAD_SYNC_TIMEOUT=$(cfg '.checks.headSyncTimeoutSeconds // 120 | floor')
SETTLE=$(cfg '.checks.settleSeconds // 30 | floor')
CHECKS_TIMEOUT=$(cfg '.checks.checksTimeoutSeconds // 7200 | floor')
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
  | "\(.key)\t\(.value.branch)\t\(.value.confirm == true)"' "$CONFIG" | head -1)
[ -n "$ENV_LINE" ] || die "unknown environment '$ENV_INPUT'. Known: $(cfg '[.environments | to_entries[] | .key, (.value.aliases // [])[]] | join(", ")')"
IFS=$'\t' read -r ENV_NAME TARGET_BRANCH ENV_CONFIRM <<<"$ENV_LINE"
TARGET_INDEX=$(branch_index "$TARGET_BRANCH")

if [ "$ENV_CONFIRM" = true ] && [ "$DRY_RUN" -eq 0 ] && [ "$YES" -eq 0 ]; then
  die "$ENV_NAME needs a confirmation. Show the plan from --dry-run, and once it is approved run again with --yes"
fi

# --- resolve the pull request -------------------------------------------------
PR=""
if [ "$TARGET_INPUT" = "latest" ]; then
  # The most recent of: your newest open, non-draft PR (by last update) and
  # your most recently merged PR (by merge time).
  OPEN_LATEST=$(gh pr list --base "$FIRST_BRANCH" --author @me --state open --limit 30 \
    --json number,isDraft,updatedAt \
    --jq 'map(select(.isDraft | not)) | sort_by(.updatedAt) | last // empty | "\(.updatedAt)\t\(.number)"') ||
    die "could not list your PRs"
  MERGED_LATEST=$(gh pr list --base "$FIRST_BRANCH" --author @me --state merged --limit 30 \
    --json number,mergedAt \
    --jq 'sort_by(.mergedAt) | last // empty | "\(.mergedAt)\t\(.number)"') ||
    die "could not list your PRs"
  PICK=$(printf '%s\n%s\n' "$OPEN_LATEST" "$MERGED_LATEST" | grep . | sort | tail -1)
  [ -n "$PICK" ] || die "no PR of yours into $FIRST_BRANCH found"
  PR="${PICK#*$'\t'}"
elif [[ "$TARGET_INPUT" =~ ^https?://([^/]+)/([^/]+)/([^/]+)/pull/([0-9]+)([/?#].*)?$ ]]; then
  URL_REPO="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
  PR="${BASH_REMATCH[4]}"
  HERE=$(gh repo view --json url --jq .url) || die "could not tell which GitHub repository this is"
  HERE="${HERE#*://}"
  [ "$(echo "$URL_REPO" | tr '[:upper:]' '[:lower:]')" = "$(echo "$HERE" | tr '[:upper:]' '[:lower:]')" ] ||
    die "$TARGET_INPUT is a PR in $URL_REPO, but this repository is $HERE"
else
  PR="${TARGET_INPUT#\#}"
fi
[[ "$PR" =~ ^[0-9]+$ ]] || die "could not read a PR number from '$TARGET_INPUT'"

PR_INFO=$(gh pr view "$PR" --json baseRefName,state,headRefOid,title \
  --jq '[.baseRefName, .state, .headRefOid, .title] | @tsv') || die "PR #$PR not found"
IFS=$'\t' read -r BASE STATE PR_HEAD TITLE <<<"$PR_INFO"

# How to run this again. `latest` can pick a different PR next time, so a
# re-run names the PR it picked.
RERUN="run the same command again"
if [ "$TARGET_INPUT" = latest ]; then
  log "latest is #$PR"
  RERUN="run the same command again with #$PR in place of latest"
fi

if [ -n "$EXPECT_HEAD" ] && [[ "$PR_HEAD" != "$EXPECT_HEAD"* ]]; then
  die "#$PR's head is now ${PR_HEAD:0:12}, not $EXPECT_HEAD as approved. Run the dry run again and get a new approval"
fi

if [ "$TARGET_INPUT" = latest ] && [ "$STATE" = OPEN ] && [ "$DRY_RUN" -eq 0 ] && [ "$YES" -eq 0 ]; then
  die "latest is #$PR ($TITLE), which is still open and would be merged. Check it's the right PR, then run again with #$PR or with --yes"
fi

START_INDEX=$(branch_index "$BASE")
[ "$START_INDEX" -ge 0 ] || die "PR #$PR targets '$BASE', which isn't in the flow ($(cfg '.branches | join(" -> ")'))"
[ "$START_INDEX" -le "$TARGET_INDEX" ] || die "PR #$PR targets '$BASE', which is past $ENV_NAME ($TARGET_BRANCH)"

[ "$DRY_RUN" -eq 1 ] && log "DRY RUN: nothing will be opened or merged"
log "PR #$PR ($STATE, head ${PR_HEAD:0:12}): $TITLE -> $ENV_NAME ($TARGET_BRANCH)"

# --- helpers ------------------------------------------------------------------
fetch() { # fetch the named branches into refs/remotes/$REMOTE/
  local specs=() b
  for b in "$@"; do specs+=("+refs/heads/$b:refs/remotes/$REMOTE/$b"); done
  git fetch -q --no-tags -- "$REMOTE" "${specs[@]}" || die "could not fetch $* from $REMOTE"
}


# In --no-wait mode, stop here with "waiting" (exit 3) so the caller can run
# the same command again later; otherwise sleep one poll interval.
wait_or_return() { # $1 = what we are waiting for
  if [ "$NO_WAIT" -eq 1 ]; then
    echo "WAITING: $1. To continue, $RERUN" >&2
    [ "$JSON" -eq 1 ] && emit_json waiting "$1"
    exit 3
  fi
  sleep "$POLL_INTERVAL"
}

# Remembers when something was first seen, across runs (--no-wait re-runs
# continue the same windows), in the repository's git directory.
STATE_DIR="$(git rev-parse --absolute-git-dir 2>/dev/null || echo /nonexistent)/deploy-skill"
since() { # $1 = key; prints the epoch seconds it was first seen; fails if it can't store it
  local f="$STATE_DIR/$1" t=""
  [ -f "$f" ] && t=$(cat "$f" 2>/dev/null)
  if ! [[ "$t" =~ ^[0-9]+$ ]]; then
    t=$(date +%s)
    { mkdir -p "$STATE_DIR" && echo "$t" >"$f"; } 2>/dev/null || return 1
  fi
  echo "$t"
}
forget() { local k; for k in "$@"; do rm -f "$STATE_DIR/$k"; done; }

# Waits for PR $1's checks to pass. Both windows start when this script first
# sees the PR's current head in that state, and carry over to a re-run:
# - no checks for noChecksTimeoutSeconds: treated as having none;
# - all passed: wait settleSeconds, then look again, so a check that only
#   starts after others finish (workflow_run, deploy previews) is not missed.
wait_checks() {
  [ "$WAIT_FOR_CHECKS" -eq 1 ] || { log "#$1: not waiting for checks (checks.waitForChecks is false)"; return 0; }
  local info n state sha now first said_settle=0 said_running=0
  while :; do
    # The state of every check, from the PR's check rollup (check runs and
    # commit statuses), so it doesn't depend on `gh pr checks` exit codes,
    # which differ between gh versions.
    info=$(gh pr view "$1" --json statusCheckRollup,headRefOid --jq '
      [.statusCheckRollup[]
       | if .__typename == "StatusContext" or (has("state") and (has("status") | not)) then
           (if .state == "SUCCESS" then "pass" elif (.state == "PENDING" or .state == "EXPECTED") then "pending" else "fail" end)
         else
           (if .status != "COMPLETED" then "pending"
            elif (.conclusion | IN("SUCCESS", "NEUTRAL", "SKIPPED")) then "pass" else "fail" end)
         end] as $s
      | [($s | length),
         (if any($s[]; . == "fail") then "fail" elif any($s[]; . == "pending") then "pending" else "pass" end),
         .headRefOid] | @tsv') || die "could not read the checks on #$1"
    IFS=$'\t' read -r n state sha <<<"$info"
    if [ "$n" -eq 0 ]; then
      first=$(since "pr$1-$sha-nochecks") || die "could not save wait state in $STATE_DIR"
      now=$(date +%s) # after since(), so the age is never negative
      if [ $((now - first)) -ge "$NO_CHECKS_TIMEOUT" ]; then
        log "#$1: no checks reported after ${NO_CHECKS_TIMEOUT}s, treating as none"
        forget "pr$1-$sha-nochecks"
        return 0
      fi
      wait_or_return "#$1 has no checks yet (treated as none after ${NO_CHECKS_TIMEOUT}s)"
      continue
    fi
    case "$state" in
      pass)
        forget "pr$1-$sha-running"
        first=$(since "pr$1-$sha-passed") || die "could not save wait state in $STATE_DIR"
        now=$(date +%s)
        if [ $((now - first)) -lt "$SETTLE" ]; then
          [ "$said_settle" -eq 1 ] || log "#$1: checks passed; waiting ${SETTLE}s in case more start"
          said_settle=1
          wait_or_return "#$1's checks passed, waiting ${SETTLE}s in case more start"
          continue
        fi
        forget "pr$1-$sha-nochecks" "pr$1-$sha-passed"
        log "#$1: all checks passed"
        return 0 ;;
      pending)
        forget "pr$1-$sha-passed"
        first=$(since "pr$1-$sha-running") || die "could not save wait state in $STATE_DIR"
        now=$(date +%s)
        if [ $((now - first)) -ge "$CHECKS_TIMEOUT" ]; then
          gh pr checks "$1" >&2
          forget "pr$1-$sha-running"
          die "checks on #$1 are still running after ${CHECKS_TIMEOUT}s"
        fi
        [ "$said_running" -eq 1 ] || log "#$1: waiting for checks to finish"
        said_running=1
        wait_or_return "checks are still running on #$1" ;;
      *)
        forget "pr$1-$sha-passed" "pr$1-$sha-running"
        gh pr checks "$1" >&2
        die "checks did not pass on #$1" ;;
    esac
  done
}

# Waits until GitHub reports PR $1's head as commit $2, so its checks are the
# checks for that commit.
wait_head() {
  local waited=0 sha
  while :; do
    sha=$(gh pr view "$1" --json headRefOid --jq .headRefOid) || die "could not read #$1"
    [ "$sha" = "$2" ] && return 0
    [ "$waited" -ge "$HEAD_SYNC_TIMEOUT" ] &&
      die "#$1's head is $sha, but its branch is at $2. Run this again in a minute"
    wait_or_return "GitHub hasn't updated #$1 to its branch's latest commit yet"
    waited=$((waited + POLL_INTERVAL))
  done
}

# True if PR $1 already has a merge on the way: auto-merge, or a merge queue.
merge_requested() {
  local r
  r=$(gh pr view "$1" --json autoMergeRequest --jq '.autoMergeRequest != null') || die "could not read #$1"
  [ "$r" = true ] && return 0
  r=$(gh api graphql -F owner='{owner}' -F repo='{repo}' -F n="$1" -f query='
    query($owner: String!, $repo: String!, $n: Int!) {
      repository(owner: $owner, name: $repo) { pullRequest(number: $n) { isInMergeQueue } } }' \
    --jq '.data.repository.pullRequest.isInMergeQueue' 2>/dev/null)
  [ "$r" = true ]
}

# Merges PR $1 with method $2, only if its head is still commit $3, then waits
# until GitHub says it is merged (a merge queue or auto-merge can delay that).
# On a re-run, a merge already on the way is not requested again.
merge() {
  local waited=0 state out head
  state=$(gh pr view "$1" --json state --jq .state) || die "could not read #$1"
  if [ "$state" = OPEN ] && ! merge_requested "$1"; then
    if ! out=$(gh pr merge "$1" "--$2" --match-head-commit "$3" 2>&1); then
      # It may still have merged, or been queued, despite the error.
      state=$(gh pr view "$1" --json state --jq .state) || die "could not read #$1"
      if [ "$state" != MERGED ] && ! merge_requested "$1"; then
        printf '%s\n' "$out" >&2
        die "merge failed on #$1"
      fi
    fi
  fi
  # Auto-merge or a merge queue merges whatever the head is when it lands, so
  # watch that the head stays the commit whose checks passed.
  while :; do
    IFS=$'\t' read -r state head <<<"$(gh pr view "$1" --json state,headRefOid --jq '[.state, .headRefOid] | @tsv')"
    [ -n "$state" ] || die "could not read #$1"
    [ "$head" = "$3" ] ||
      die "#$1's head changed to ${head:0:12} after its checks passed on ${3:0:12}$([ "$state" = MERGED ] && echo ", and it was merged that way: check what landed" || echo ". If auto-merge is on, turn it off, then $RERUN")"
    case "$state" in
      MERGED) log "#$1: merged"; return 0 ;;
      CLOSED) die "#$1 was closed without being merged" ;;
    esac
    [ "$waited" -eq 0 ] && log "#$1: not merged yet (merge queue or auto-merge), waiting"
    [ "$waited" -ge "$MERGE_TIMEOUT" ] &&
      die "#$1 is still not merged after ${MERGE_TIMEOUT}s. Once it merges, $RERUN"
    wait_or_return "#$1 is queued to merge (merge queue or auto-merge)"
    waited=$((waited + POLL_INTERVAL))
  done
}

# Fills {head} {base} {Head} {Base} {pr} {title} {env} in a template, in one
# pass, so a placeholder inside a PR title is left alone.
render() { # $1 = template, $2 = head, $3 = base
  jq -rn --arg t "$1" --arg head "$2" --arg base "$3" --arg pr "$PR" \
    --arg title "$TITLE" --arg env "$ENV_NAME" '
    def cap: if length > 0 then (.[0:1] | ascii_upcase) + .[1:] else . end;
    {head: $head, base: $base, Head: ($head | cap), Base: ($base | cap), pr: $pr, title: $title, env: $env} as $v
    | $t | gsub("\\{(?<k>head|Head|base|Base|pr|title|env)\\}"; $v[.k])'
}

# Set once something upstream changes (or, in a dry run, would change), so
# later hops know their branch moves.
UPSTREAM_CHANGED=0
PROMOTIONS_MERGED=""

promote() { # $1 = head, $2 = base
  local head="$1" base="$2" pr n sha title_t body_t
  fetch "$head" "$base"
  # Commits on $head that $base doesn't have.
  n=$(git rev-list --count "refs/remotes/$REMOTE/$base..refs/remotes/$REMOTE/$head") ||
    die "could not compare $base and $head"
  sha=$(git rev-parse "refs/remotes/$REMOTE/$head") || die "could not read $REMOTE/$head"
  # Only PRs from this repository: a fork's branch can share the name.
  pr=$(gh pr list --base "$base" --head "$head" --state open --json number,isCrossRepository \
    --jq 'map(select(.isCrossRepository | not)) | .[0].number // empty') || die "could not list PRs into $base"

  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -n "$pr" ]; then
      log "would wait for open #$pr's checks and merge it with --$PROMOTION_MERGE_METHOD"
      hop "$pr" "$head" "$base" would-merge
      UPSTREAM_CHANGED=1
    elif [ "$n" -gt 0 ] || [ "$UPSTREAM_CHANGED" -eq 1 ]; then
      title_t=$(jq -r --arg b "$base" '.promotionPr.titles[$b] // .promotionPr.title // "{Head}"' "$CONFIG")
      log "would open a $head -> $base PR titled \"$(render "$title_t" "$head" "$base")\" and merge it with --$PROMOTION_MERGE_METHOD"
      hop - "$head" "$base" would-open
      UPSTREAM_CHANGED=1
    else
      log "$head -> $base: nothing to promote, skipping"
      hop - "$head" "$base" skipped
    fi
    return 0
  fi

  if [ "$n" -eq 0 ]; then
    if [ -n "$pr" ]; then
      log "$head -> $base: nothing to promote; leaving open #$pr as it is"
      hop "$pr" "$head" "$base" skipped
    else
      log "$head -> $base: nothing to promote, skipping"
      hop - "$head" "$base" skipped
    fi
    return 0
  fi

  if [ -z "$pr" ]; then
    title_t=$(jq -r --arg b "$base" '.promotionPr.titles[$b] // .promotionPr.title // "{Head}"' "$CONFIG")
    body_t=$(cfg '.promotionPr.body // "Promote `{head}` to `{base}`. Includes #{pr} ({title})."')
    pr=$(gh pr create --base "$base" --head "$head" \
      --title "$(render "$title_t" "$head" "$base")" \
      --body "$(render "$body_t" "$head" "$base")" | grep -oE '[0-9]+$') ||
      die "could not open a $head -> $base PR"
    log "Opened #$pr ($head -> $base)"
    [ "$NO_WAIT" -eq 1 ] || sleep "$REGISTER_DELAY" # give CI a moment to register
  else
    log "Reusing open #$pr ($head -> $base)"
    wait_head "$pr" "$sha"
    # Its branch just moved: give CI a moment to start on the new commit.
    [ "$UPSTREAM_CHANGED" -eq 1 ] && [ "$NO_WAIT" -eq 0 ] && sleep "$REGISTER_DELAY"
  fi
  wait_checks "$pr"
  merge "$pr" "$PROMOTION_MERGE_METHOD" "$sha"
  PROMOTIONS_MERGED="$PROMOTIONS_MERGED $pr"
  hop "$pr" "$head" "$base" merged
  UPSTREAM_CHANGED=1
}

# --- run the chain ------------------------------------------------------------
case "$STATE" in
  OPEN)
    if [ "$DRY_RUN" -eq 1 ]; then
      log "would wait for #$PR's checks and merge it into $BASE with --$MERGE_METHOD"
      hop "$PR" feature "$BASE" would-merge
    else
      wait_checks "$PR"
      merge "$PR" "$MERGE_METHOD" "$PR_HEAD"
      hop "$PR" feature "$BASE" merged
    fi
    UPSTREAM_CHANGED=1
    ;;
  MERGED)
    log "#$PR already merged into $BASE"
    hop "$PR" feature "$BASE" skipped
    ;;
  *) die "PR #$PR is $STATE" ;;
esac

i="$START_INDEX"
while [ "$i" -lt "$TARGET_INDEX" ]; do
  promote "$(branch_at "$i")" "$(branch_at $((i + 1)))"
  i=$((i + 1))
done

if [ "$DRY_RUN" -eq 1 ]; then
  MSG="dry run, #$PR would reach $ENV_NAME ($TARGET_BRANCH)"
  echo "DONE: $MSG" >&"$([ "$JSON" -eq 1 ] && echo 2 || echo 1)"
  [ "$JSON" -eq 1 ] && emit_json dry-run "$MSG"
  exit 0
fi

# --- check it landed ----------------------------------------------------------
# Is commit $1 on commit $2? 0 yes, 1 no, 2 can't tell. A shallow clone lacks
# the history to answer locally, so then GitHub is asked.
contains() {
  local rc st
  if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" != true ]; then
    git merge-base --is-ancestor "$1" "$2" 2>/dev/null
    rc=$?
    [ "$rc" -le 1 ] && return "$rc"
  fi
  st=$(gh api "repos/{owner}/{repo}/compare/$2...$1" --jq .status 2>/dev/null) || return 2
  case "$st" in
    behind | identical) return 0 ;;
    ahead | diverged) return 1 ;;
    *) return 2 ;;
  esac
}

# True if a promotion was squashed or rebased (by the config, or by a merge
# queue's own setting), which copies commits instead of carrying them over.
promotion_copied() {
  local pr oid parents
  [ "$START_INDEX" -lt "$TARGET_INDEX" ] || return 1
  [ "$PROMOTION_MERGE_METHOD" = merge ] || return 0
  for pr in $PROMOTIONS_MERGED; do
    oid=$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty') || continue
    [ -n "$oid" ] || continue
    parents=$(gh api "repos/{owner}/{repo}/commits/$oid" --jq '.parents | length' 2>/dev/null) || continue
    [ "$parents" = 1 ] && return 0
  done
  return 1
}

# The feature PR's merge commit must now be on the target branch.
MERGE_COMMIT=$(gh pr view "$PR" --json mergeCommit --jq '.mergeCommit.oid // empty') ||
  die "could not read #$PR's merge commit"
[ -n "$MERGE_COMMIT" ] || die "#$PR has no merge commit, so it can't be confirmed on $TARGET_BRANCH"
fetch "$TARGET_BRANCH"
TIP=$(git rev-parse "refs/remotes/$REMOTE/$TARGET_BRANCH") || die "could not read $REMOTE/$TARGET_BRANCH"
NOTE=""
contains "$MERGE_COMMIT" "$TIP"
case $? in
  0)
    VERIFIED=true
    log "#$PR's merge commit ${MERGE_COMMIT:0:12} is on $TARGET_BRANCH" ;;
  1)
    if promotion_copied; then
      VERIFIED=false
      NOTE="a promotion was squashed or rebased, so #$PR's commit can't be traced to $TARGET_BRANCH; check it there"
    else
      die "#$PR's merge commit ${MERGE_COMMIT:0:12} is not on $TARGET_BRANCH, although every hop reported success"
    fi ;;
  *)
    VERIFIED=false
    NOTE="couldn't check that #$PR's merge commit ${MERGE_COMMIT:0:12} is on $TARGET_BRANCH" ;;
esac

MSG="#$PR is on $ENV_NAME ($TARGET_BRANCH)"
[ -n "$NOTE" ] && MSG="$MSG (not verified: $NOTE)"
if [ "$JSON" -eq 1 ]; then
  echo "DONE: $MSG" >&2
  emit_json "done" "$MSG"
else
  echo "DONE: $MSG"
fi
