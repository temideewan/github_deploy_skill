#!/usr/bin/env bash
# Checks what the deploy skill needs: git, the GitHub CLI (signed in), jq, and
# a GitHub remote in the current repository.
#
# Usage: check-deps.sh [--install] [--no-repo]
#   --install   install missing tools with Homebrew (macOS/Linux) or apt
#   --no-repo   skip the repository checks (e.g. when installing for the user)
#
# Prints one line per check and exits 1 if anything is missing.
set -uo pipefail

INSTALL=0
CHECK_REPO=1
for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=1 ;;
    --no-repo) CHECK_REPO=0 ;;
    *) echo "usage: check-deps.sh [--install] [--no-repo]" >&2; exit 2 ;;
  esac
done

MIN_GH="2.20.0" # `gh pr checks --watch` and `--json` on pr commands
MIN_JQ="1.6"    # IN(), ascii_downcase, any/2
FAILED=0
TOOLS_MISSING=0 # a tool, which --install can fix

ok() { echo "ok    $*"; }
bad() { echo "MISSING $*"; FAILED=1; }

# version_ge A B: true if A >= B (dotted numbers)
version_ge() {
  [ "$(printf '%s\n%s\n' "$2" "$1" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = "$2" ]
}

install_hint() { # $1 = package
  if command -v brew >/dev/null 2>&1; then
    echo "brew install $1"
  elif command -v apt-get >/dev/null 2>&1; then
    if [ "$1" = gh ]; then
      echo "sudo apt-get install gh   (or see https://github.com/cli/cli/blob/trunk/docs/install_linux.md)"
    else
      echo "sudo apt-get install $1"
    fi
  else
    case "$1" in
      gh) echo "see https://cli.github.com" ;;
      jq) echo "see https://jqlang.github.io/jq/download/" ;;
      *) echo "install $1 with your package manager" ;;
    esac
  fi
}

try_install() { # $1 = package
  [ "$INSTALL" -eq 1 ] || return 1
  if command -v brew >/dev/null 2>&1; then
    echo "installing $1 with Homebrew..."
    brew install "$1" >/dev/null && return 0
  elif command -v apt-get >/dev/null 2>&1; then
    echo "installing $1 with apt (needs sudo)..."
    sudo apt-get install -y "$1" >/dev/null && return 0
  fi
  return 1
}

need_tool() { # $1 = command, $2 = package, $3 = min version, $4 = version command
  local cmd="$1" pkg="$2" min="$3" version
  if ! command -v "$cmd" >/dev/null 2>&1; then
    try_install "$pkg" || { bad "$cmd: not installed. Install: $(install_hint "$pkg")"; TOOLS_MISSING=1; return; }
  fi
  version=$(eval "$4" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)
  if [ -n "$min" ] && [ -n "$version" ] && ! version_ge "$version" "$min"; then
    bad "$cmd $version is older than $min. Upgrade: $(install_hint "$pkg" | sed 's/install/upgrade/')"
    TOOLS_MISSING=1
    return
  fi
  ok "$cmd ${version:-}"
}

need_tool git git "" "git --version"
need_tool gh gh "$MIN_GH" "gh --version"
need_tool jq jq "$MIN_JQ" "jq --version"

if command -v gh >/dev/null 2>&1; then
  if gh auth status >/dev/null 2>&1; then
    ok "gh is signed in"
  else
    bad "gh is not signed in. Run: gh auth login"
  fi
fi

if [ "$CHECK_REPO" -eq 1 ] && command -v git >/dev/null 2>&1; then
  if root=$(git rev-parse --show-toplevel 2>/dev/null); then
    ok "git repository: $root"
    remotes=$(git remote -v 2>/dev/null | awk '{print $2}' | sort -u)
    if echo "$remotes" | grep -q 'github\.com'; then
      ok "GitHub remote"
    else
      bad "no GitHub remote in this repository (gh needs one to find the PRs)"
    fi
  else
    bad "not inside a git repository"
  fi
fi

if [ "$FAILED" -eq 1 ]; then
  if [ "$INSTALL" -eq 0 ] && [ "$TOOLS_MISSING" -eq 1 ]; then
    echo "Some tools are missing. Re-run with ${DEPLOY_INSTALL_FLAG:---install} to install them automatically."
  fi
  exit 1
fi
echo "All requirements met."
