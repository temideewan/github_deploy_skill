#!/usr/bin/env bash
# Installs the deploy skill for one or more AI coding agents.
set -euo pipefail

usage() {
  cat <<'EOF'
Installs the deploy skill (promote a GitHub PR up a branch chain).

  curl -fsSL https://raw.githubusercontent.com/temideewan/github_deploy_skill/main/install.sh | bash
  curl -fsSL .../install.sh | bash -s -- --agent codex,cursor --install-deps
  ./install.sh --project ~/code/my-app

Options:
  --agent LIST     which agents to install for, comma-separated (default: claude):
                     claude    .claude/skills     (~/.claude/skills)
                     codex     .agents/skills     (~/.agents/skills)
                     agents    .agents/skills     (~/.agents/skills), the shared
                               folder read by Codex, Gemini CLI, Cursor and Copilot
                     gemini    .gemini/skills     (~/.gemini/skills)
                     cursor    .cursor/skills     (~/.cursor/skills)
                     copilot   .github/skills     (~/.copilot/skills)
                     agents-md a section in AGENTS.md telling any agent how to
                               use the scripts (project only)
                   Agents that read several folders (Cursor and Copilot also
                   read .claude/skills) may list the skill twice if you install
                   it in more than one of them.
  --project DIR    install into the git repository DIR (default: the current one)
  --user           install into your home directory, for every project
  --name NAME      skill name and folder (default: deploy)
  --force          replace an existing install of the same name
  --install-deps   install missing gh/jq with Homebrew or apt
  --no-config      don't create deploy.config.json in the project
  --remote NAME    git remote to read branches from for the config (default: origin)
  --ref REF        branch or tag to install from when downloading (default: main)
  -h, --help       show this help
EOF
}

REPO_URL="${DEPLOY_SKILL_REPO:-https://github.com/temideewan/github_deploy_skill.git}"
REF="main"
SCOPE=project
PROJECT_DIR=""
NAME="deploy"
FORCE=0
INSTALL_DEPS=0
WRITE_CONFIG=1
AGENTS="claude"
REMOTE="origin"

fail() { echo "install: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --agent | --agents) [ $# -ge 2 ] || fail "--agent needs a value"; AGENTS="$2"; shift ;;
    --project) [ $# -ge 2 ] || fail "--project needs a directory"; SCOPE=project; PROJECT_DIR="$2"; shift ;;
    --user) SCOPE=user ;;
    --name) [ $# -ge 2 ] || fail "--name needs a value"; NAME="$2"; shift ;;
    --force) FORCE=1 ;;
    --install-deps) INSTALL_DEPS=1 ;;
    --no-config) WRITE_CONFIG=0 ;;
    --remote) [ $# -ge 2 ] || fail "--remote needs a value"; REMOTE="$2"; shift ;;
    --ref) [ $# -ge 2 ] || fail "--ref needs a value"; REF="$2"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) fail "unknown option '$1' (see --help)" ;;
  esac
  shift
done

[[ "$NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "--name must be lowercase letters, digits and dashes"
[[ "$REMOTE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "--remote must be a git remote name"

# Skills folder for agent $1, relative to the project or home directory.
skills_dir() {
  case "$1" in
    claude) echo ".claude/skills" ;;
    codex | agents) echo ".agents/skills" ;;
    gemini) echo ".gemini/skills" ;;
    cursor) echo ".cursor/skills" ;;
    copilot) [ "$SCOPE" = user ] && echo ".copilot/skills" || echo ".github/skills" ;;
    *) return 1 ;;
  esac
}

AGENTS_MD=0
DIRS=() # unique skills folders to install into
for a in $(echo "$AGENTS" | tr ',' ' '); do
  if [ "$a" = agents-md ]; then
    [ "$SCOPE" = project ] || fail "--agent agents-md is for a project install, not --user"
    AGENTS_MD=1
    continue
  fi
  d=$(skills_dir "$a") || fail "unknown agent '$a' (claude, codex, agents, gemini, cursor, copilot, agents-md)"
  case " ${DIRS[*]:-} " in *" $d "*) ;; *) DIRS+=("$d") ;; esac
done
# AGENTS.md on its own: the files go in the shared folder.
[ "${#DIRS[@]}" -gt 0 ] || DIRS=(".agents/skills")

# --- find the skill's files: this clone, or a fresh download --------------------
SOURCE=""
SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fi
if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/skills/deploy/SKILL.md" ]; then
  SOURCE="$SCRIPT_DIR/skills/deploy"
else
  command -v git >/dev/null 2>&1 || fail "git is required to download the skill"
  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT
  echo "Downloading the skill ($REF)..."
  git clone -q --depth 1 --branch "$REF" "$REPO_URL" "$TMP/repo" || fail "could not clone $REPO_URL at '$REF' (a branch or tag)"
  SOURCE="$TMP/repo/skills/deploy"
  [ -f "$SOURCE/SKILL.md" ] || fail "the download has no skills/deploy/SKILL.md"
fi

# --- where to install -----------------------------------------------------------
if [ "$SCOPE" = user ]; then
  BASE="$HOME"
else
  if [ -z "$PROJECT_DIR" ]; then
    PROJECT_DIR=$(git rev-parse --show-toplevel 2>/dev/null) ||
      fail "not inside a git repository: pass --project DIR, or --user"
  fi
  [ -d "$PROJECT_DIR" ] || fail "'$PROJECT_DIR' is not a directory"
  PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd)
  git -C "$PROJECT_DIR" rev-parse --show-toplevel >/dev/null 2>&1 ||
    fail "'$PROJECT_DIR' is not a git repository (the skill works on a repository's branches). Use --user to install for every project instead"
  BASE="$PROJECT_DIR"
fi

# AGENTS.md: an existing section must have exactly one start and one end
# marker, in that order, or rewriting it could drop the rest of the file.
export MD_START="<!-- $NAME skill: start -->"
export MD_END="<!-- $NAME skill: end -->"
if [ "$AGENTS_MD" -eq 1 ] && [ -f "$PROJECT_DIR/AGENTS.md" ]; then
  # Line endings may be CRLF: compare without the CR, as the rewrite does.
  md_lines() { tr -d '\r' <"$PROJECT_DIR/AGENTS.md"; }
  starts=$(md_lines | grep -cxF "$MD_START" || true)
  ends=$(md_lines | grep -cxF "$MD_END" || true)
  if [ "$starts" -ne 0 ] || [ "$ends" -ne 0 ]; then
    first_start=$(md_lines | { grep -nxF "$MD_START" || true; } | head -1 | cut -d: -f1)
    first_end=$(md_lines | { grep -nxF "$MD_END" || true; } | head -1 | cut -d: -f1)
    if [ "$starts" -ne 1 ] || [ "$ends" -ne 1 ] || [ "${first_start:-0}" -ge "${first_end:-0}" ]; then
      fail "$PROJECT_DIR/AGENTS.md has an incomplete $NAME section (it needs one \"$MD_START\" line, then one \"$MD_END\" line). Fix or remove it, then run this again"
    fi
  fi
fi

# Check every destination before touching any.
for d in "${DIRS[@]}"; do
  dest="$BASE/$d/$NAME"
  if [ -e "$dest" ] && [ "$FORCE" -ne 1 ]; then
    fail "$dest already exists (use --force to replace it, or --name to install beside it)"
  fi
done

INSTALLED=()
for d in "${DIRS[@]}"; do
  dest="$BASE/$d/$NAME"
  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"
  cp -R "$SOURCE" "$dest"
  chmod +x "$dest"/scripts/*.sh
  if [ "$NAME" != deploy ]; then
    # The skill's name must match its folder.
    sed -i.bak "s/^name: deploy$/name: $NAME/" "$dest/SKILL.md" && rm -f "$dest/SKILL.md.bak"
  fi
  INSTALLED+=("$dest")
  echo "Installed the skill to $dest"
done
DEST="${INSTALLED[0]}"

# --- AGENTS.md, for agents without skills -----------------------------------------
if [ "$AGENTS_MD" -eq 1 ]; then
  REL="${DEST#"$BASE"/}"
  MD="$PROJECT_DIR/AGENTS.md"
  START="$MD_START"
  END="$MD_END"
  BLOCK=$(cat <<EOF
$START
## Deploying pull requests

When asked to deploy or promote a pull request to an environment ("deploy #123 to staging", "ship my latest PR to prod"), or to set up or change the deploy flow, follow \`$REL/SKILL.md\`. Its scripts are in \`$REL/scripts/\`, and the flow is in \`deploy.config.json\`.
$END
EOF
)
  if [ -f "$MD" ] && tr -d '\r' <"$MD" | grep -qxF "$START"; then
    # Replace the existing block.
    # Values go through the environment: macOS awk rejects newlines in -v.
    MD_BLOCK="$BLOCK" awk '
      { line = $0; sub(/\r$/, "", line) }
      line == ENVIRON["MD_START"] { print ENVIRON["MD_BLOCK"]; skip = 1; next }
      line == ENVIRON["MD_END"] { skip = 0; next }
      !skip { print }' "$MD" >"$MD.tmp" || { rm -f "$MD.tmp"; fail "could not update $MD"; }
    mv "$MD.tmp" "$MD"
    echo "Updated the $NAME section in $MD"
  else
    { [ -s "$MD" ] && printf '\n'; printf '%s\n' "$BLOCK"; } >>"$MD"
    echo "Added a $NAME section to $MD"
  fi
fi

# --- requirements ---------------------------------------------------------------
DEPS_ARGS=()
[ "$INSTALL_DEPS" -eq 1 ] && DEPS_ARGS+=(--install)
if [ "$SCOPE" = user ]; then
  DEPS_ARGS+=(--no-repo)
  DEPS_DIR="$PWD"
else
  DEPS_DIR="$PROJECT_DIR"
fi
echo
echo "Checking requirements:"
if ! (cd "$DEPS_DIR" && DEPLOY_INSTALL_FLAG=--install-deps bash "$DEST/scripts/check-deps.sh" ${DEPS_ARGS[@]+"${DEPS_ARGS[@]}"}); then
  echo
  echo "The skill is installed, but some requirements are missing (see above)."
fi

# --- a starting config for a project install -------------------------------------
if [ "$SCOPE" = project ] && [ "$WRITE_CONFIG" -eq 1 ]; then
  CONFIG="$PROJECT_DIR/deploy.config.json"
  if [ -f "$PROJECT_DIR/.claude/deploy.config.json" ]; then
    CONFIG="$PROJECT_DIR/.claude/deploy.config.json"
    echo
    echo "Keeping the existing $CONFIG"
  elif [ -f "$CONFIG" ]; then
    echo
    echo "Keeping the existing $CONFIG"
  elif command -v jq >/dev/null 2>&1; then
    # Suggest a chain from the remote branches that exist, in the usual order.
    REMOTE_BRANCHES=$(git -C "$PROJECT_DIR" ls-remote --heads "$REMOTE" 2>/dev/null | sed 's#.*refs/heads/##' || true)
    CHAIN=()
    for b in develop development dev staging stage qa uat release main master production prod; do
      printf '%s\n' "$REMOTE_BRANCHES" | grep -qx "$b" || continue
      # main and master both present: main is the live one.
      [ "$b" = master ] && printf '%s\n' "$REMOTE_BRANCHES" | grep -qx main && continue
      CHAIN+=("$b")
    done
    if [ "${#CHAIN[@]}" -ge 2 ]; then
      # The last branch is prod (confirm first); staging/stage are staging;
      # any other keeps its branch name.
      printf '%s\n' "${CHAIN[@]}" | jq -R . | jq -s --arg remote "$REMOTE" '
        . as $b
        | ($b | length) as $n
        | {
            version: 1,
            remote: $remote,
            branches: $b,
            environments: (
              [range(1; $n) as $i | $b[$i] as $br
               | if $i == $n - 1 then {key: "prod", value: {branch: $br, aliases: (["production", "live"] - [$br]), confirm: true}}
                 elif ($br | IN("staging", "stage")) then {key: "staging", value: {branch: $br}}
                 else {key: $br, value: {branch: $br}} end]
              | from_entries),
            mergeMethod: "merge",
            promotionMergeMethod: "merge",
            promotionPr: { title: "{Head}", body: "Promote `{head}` to `{base}`. Includes #{pr} ({title})." },
            checks: { waitForChecks: true, noChecksTimeoutSeconds: 180, pollIntervalSeconds: 30, registerDelaySeconds: 10, settleSeconds: 30, checksTimeoutSeconds: 7200 }
          }' >"$CONFIG.tmp"
      if (cd "$PROJECT_DIR" && bash "$DEST/scripts/promote.sh" --validate --config "$CONFIG.tmp" >/dev/null 2>&1); then
        mv "$CONFIG.tmp" "$CONFIG"
        echo
        echo "Created $CONFIG from your remote branches: ${CHAIN[*]}"
      else
        rm -f "$CONFIG.tmp"
      fi
    fi
    if [ ! -f "$CONFIG" ]; then
      jq --arg remote "$REMOTE" '.remote = $remote' "$DEST/deploy.config.example.json" >"$CONFIG"
      echo
      echo "Created $CONFIG from the example (development -> staging -> main)."
      MISSING=""
      for b in $(jq -r '.branches[]' "$CONFIG"); do
        printf '%s\n' "$REMOTE_BRANCHES" | grep -qx "$b" || MISSING="$MISSING $b"
      done
      if [ -n "$MISSING" ]; then
        echo "WARNING: these branches don't exist on $REMOTE:$MISSING."
        echo "Edit $CONFIG to match your branches before deploying (or ask your agent to \"set up my deploy flow\")."
      fi
    fi
  fi
  if [ -f "$CONFIG" ]; then
    echo
    (cd "$PROJECT_DIR" && bash "$DEST/scripts/promote.sh" --describe) || true
    echo
    echo "Review it, then commit ${CONFIG#"$PROJECT_DIR"/} so your team shares the flow."
  fi
fi

echo
echo "Done. Ask your agent, for example: \"deploy #123 to staging\" or \"set up my deploy flow\"."
