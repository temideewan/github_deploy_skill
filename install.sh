#!/usr/bin/env bash
# Installs the deploy skill for Claude Code.
#
#   curl -fsSL https://raw.githubusercontent.com/temideewan/github_deploy_skill/main/install.sh | bash
#   curl -fsSL .../install.sh | bash -s -- --user --install-deps
#   ./install.sh --project ~/code/my-app
#
# Options:
#   --project DIR    install into DIR/.claude/skills/<name> (default: the current git repository)
#   --user           install into ~/.claude/skills/<name>, for every project
#   --name NAME      skill name and folder (default: deploy)
#   --force          replace an existing install of the same name
#   --install-deps   install missing gh/jq with Homebrew or apt
#   --no-config      don't create .claude/deploy.config.json in the project
#   --ref REF        branch or tag to install from when downloading (default: main)
set -euo pipefail

REPO_URL="${DEPLOY_SKILL_REPO:-https://github.com/temideewan/github_deploy_skill.git}"
REF="main"
SCOPE=project
PROJECT_DIR=""
NAME="deploy"
FORCE=0
INSTALL_DEPS=0
WRITE_CONFIG=1

fail() { echo "install: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || fail "--project needs a directory"; SCOPE=project; PROJECT_DIR="$2"; shift ;;
    --user) SCOPE=user ;;
    --name) [ $# -ge 2 ] || fail "--name needs a value"; NAME="$2"; shift ;;
    --force) FORCE=1 ;;
    --install-deps) INSTALL_DEPS=1 ;;
    --no-config) WRITE_CONFIG=0 ;;
    --ref) [ $# -ge 2 ] || fail "--ref needs a value"; REF="$2"; shift ;;
    -h | --help) sed -n '2,17p' "$0" 2>/dev/null || true; exit 0 ;;
    *) fail "unknown option '$1' (see --help)" ;;
  esac
  shift
done

[[ "$NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "--name must be lowercase letters, digits and dashes"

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
  git clone -q --depth 1 --branch "$REF" "$REPO_URL" "$TMP/repo" || fail "could not clone $REPO_URL"
  SOURCE="$TMP/repo/skills/deploy"
  [ -f "$SOURCE/SKILL.md" ] || fail "the download has no skills/deploy/SKILL.md"
fi

# --- where to install -----------------------------------------------------------
if [ "$SCOPE" = user ]; then
  DEST="$HOME/.claude/skills/$NAME"
else
  if [ -z "$PROJECT_DIR" ]; then
    PROJECT_DIR=$(git rev-parse --show-toplevel 2>/dev/null) ||
      fail "not inside a git repository: pass --project DIR, or --user"
  fi
  [ -d "$PROJECT_DIR" ] || fail "'$PROJECT_DIR' is not a directory"
  PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd)
  DEST="$PROJECT_DIR/.claude/skills/$NAME"
fi

if [ -e "$DEST" ]; then
  [ "$FORCE" -eq 1 ] || fail "$DEST already exists (use --force to replace it, or --name to install beside it)"
  rm -rf "$DEST"
fi

mkdir -p "$(dirname "$DEST")"
cp -R "$SOURCE" "$DEST"
chmod +x "$DEST"/scripts/*.sh
if [ "$NAME" != deploy ]; then
  # The skill's name must match its folder.
  sed -i.bak "s/^name: deploy$/name: $NAME/" "$DEST/SKILL.md" && rm -f "$DEST/SKILL.md.bak"
fi
echo "Installed the skill to $DEST"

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
if ! (cd "$DEPS_DIR" && bash "$DEST/scripts/check-deps.sh" ${DEPS_ARGS[@]+"${DEPS_ARGS[@]}"}); then
  echo
  echo "The skill is installed, but some requirements are missing (see above)."
  [ "$INSTALL_DEPS" -eq 1 ] || echo "Re-run with --install-deps to install gh and jq automatically."
fi

# --- a starting config for a project install -------------------------------------
if [ "$SCOPE" = project ] && [ "$WRITE_CONFIG" -eq 1 ]; then
  CONFIG="$PROJECT_DIR/.claude/deploy.config.json"
  if [ -f "$CONFIG" ]; then
    echo
    echo "Keeping the existing $CONFIG"
  elif command -v jq >/dev/null 2>&1; then
    # Suggest a chain from the remote branches that exist, in the usual order.
    REMOTE_BRANCHES=$(git -C "$PROJECT_DIR" ls-remote --heads origin 2>/dev/null | sed 's#.*refs/heads/##' || true)
    CHAIN=()
    for b in develop development dev staging stage qa release main master production prod; do
      if printf '%s\n' "$REMOTE_BRANCHES" | grep -qx "$b"; then CHAIN+=("$b"); fi
    done
    if [ "${#CHAIN[@]}" -ge 2 ]; then
      printf '%s\n' "${CHAIN[@]}" | jq -R . | jq -s '
        . as $b
        | def env_name($x):
            if ($x | IN("main", "master", "production", "prod")) then "prod"
            elif ($x | IN("staging", "stage")) then "staging"
            else $x end;
          {
            version: 1,
            remote: "origin",
            branches: $b,
            environments: (
              [$b[1:][] | {key: env_name(.), value: ({branch: .}
                + (if env_name(.) == "prod" then {aliases: ["production"], confirm: true} else {} end))}]
              | from_entries),
            mergeMethod: "merge",
            promotionMergeMethod: "merge",
            promotionPr: { title: "{Head}", body: "Promote `{head}` to `{base}`. Includes #{pr} ({title})." },
            checks: { waitForChecks: true, noChecksTimeoutSeconds: 180, pollIntervalSeconds: 30, registerDelaySeconds: 10 }
          }' >"$CONFIG.tmp"
      if bash "$DEST/scripts/promote.sh" --validate --config "$CONFIG.tmp" >/dev/null 2>&1; then
        mv "$CONFIG.tmp" "$CONFIG"
        echo
        echo "Created $CONFIG from your remote branches: ${CHAIN[*]}"
      else
        rm -f "$CONFIG.tmp"
      fi
    fi
    if [ ! -f "$CONFIG" ]; then
      cp "$DEST/deploy.config.example.json" "$CONFIG"
      echo
      echo "Created $CONFIG from the example (development -> staging -> main). Edit it to match your branches."
    fi
  fi
  if [ -f "$CONFIG" ]; then
    echo
    (cd "$PROJECT_DIR" && bash "$DEST/scripts/promote.sh" --describe) || true
    echo
    echo "Review it, then commit .claude/deploy.config.json so your team shares the flow."
  fi
fi

echo
echo "Done. In Claude Code, say for example: \"deploy #123 to staging\" or \"set up my deploy flow\"."
