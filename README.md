# github-deploy: a Claude Code skill for promoting pull requests

Tell Claude Code **"deploy #123 to staging"** and it moves the pull request up your branch chain, one hop at a time. At each hop it waits for CI, stops on the first failure, and merges.

```
feature PR ──▶ development ──▶ staging ──▶ main
               (merge #123)    (open/merge   (open/merge
                               "Development") "Staging")
```

You define the chain once per project in `.claude/deploy.config.json`: the branches, the environment names, which environments need a confirmation, merge methods, and PR titles. Claude can write the config for you by asking a few questions.

## Install

**Into one project** (run inside the project's git repository):

```bash
curl -fsSL https://raw.githubusercontent.com/temideewan/github_deploy_skill/main/install.sh | bash
```

**For every project** (installs to `~/.claude/skills/deploy`):

```bash
curl -fsSL https://raw.githubusercontent.com/temideewan/github_deploy_skill/main/install.sh | bash -s -- --user
```

**As a Claude Code plugin:**

```
/plugin marketplace add temideewan/github_deploy_skill
/plugin install github-deploy@github-deploy-skill
```

The installer:
- copies the skill into `.claude/skills/deploy`, or `~/.claude/skills/deploy` with `--user`;
- checks the requirements and tells you how to install anything missing. With `--install-deps` it installs `gh` and `jq` itself, using Homebrew or apt;
- for a project install, writes a starting `.claude/deploy.config.json` from the branches it finds on `origin` (for example `develop`, `qa`, `main`) and prints the flow, so you can check it.

| Option | |
|---|---|
| `--project DIR` | Install into `DIR` instead of the current repository |
| `--user` | Install for all projects |
| `--name NAME` | A different skill name, e.g. `--name ship` (useful if you already have a `deploy` skill) |
| `--force` | Replace an existing install. An existing config is always kept. |
| `--install-deps` | Install missing `gh` and `jq` |
| `--no-config` | Don't create a config |
| `--ref REF` | Install from a branch or tag (default `main`) |

### Requirements

- `git`
- [GitHub CLI](https://cli.github.com) `gh` 2.20 or later, signed in (`gh auth login`)
- [`jq`](https://jqlang.github.io/jq/) 1.6 or later
- bash 3.2 or later (the version that ships with macOS is fine)

To check them yourself: `bash .claude/skills/deploy/scripts/check-deps.sh`.

## Use

In Claude Code:

- "deploy #123 to staging"
- "https://github.com/acme/app/pull/123 is ready for prod"
- "ship my latest PR to production". "Latest" means your most recent open PR into the first branch, or your last merged one.
- "set up my deploy flow" / "change the deploy flow so QA comes before staging"

What happens on a deploy:
- **Environments marked `confirm`** (production in the default config): Claude first shows a dry run and asks before running.
- **Any other environment:** asking to deploy is the go-ahead, so it runs without a further question.
- **It runs in the background** and reports each hop: the PR, the two branches, and whether it was merged or skipped.
- **On a failed check or a blocked merge**, it stops and tells you which PR and which check. It never bypasses checks or branch protection.

You can also run the script directly:

```bash
S=.claude/skills/deploy/scripts
bash $S/promote.sh --describe                 # show the flow
bash $S/promote.sh --validate                 # check the config
bash $S/promote.sh 123 staging --dry-run      # what would happen
bash $S/promote.sh 123 staging                # do it
```

## Configure

```json
{
  "branches": ["development", "staging", "main"],
  "environments": {
    "staging": { "branch": "staging", "aliases": ["stage"] },
    "prod": { "branch": "main", "aliases": ["production", "live"], "confirm": true }
  },
  "mergeMethod": "merge",
  "promotionMergeMethod": "merge",
  "promotionPr": { "title": "{Head}", "body": "Promote `{head}` to `{base}`. Includes #{pr} ({title})." }
}
```

- **`branches`** is the chain, in order. Feature PRs land on the first one.
- **`environments`** names the branches you deploy to.
- **A PR can start partway up the chain**, so a hotfix PR into `staging` can go straight to `main`.
- **When there's nothing to promote**, the hop is skipped. **When a promotion PR is already open**, it's reused.

[`skills/deploy/reference.md`](skills/deploy/reference.md) has every field (CI wait times, per-branch PR titles, template placeholders) and example flows.

## How it works

`skills/deploy/scripts/promote.sh` does the work with the GitHub CLI:
1. **The feature PR:** wait for its checks (`gh pr checks --watch`), then merge it (`gh pr merge`).
2. **Each promotion hop** (`branch -> next branch`):
   - reuse an open PR, or open one if the branches differ;
   - wait for its checks;
   - merge it.

Promotion PRs use merge commits by default. Squashing them makes the long-lived branches' histories diverge, so later promotions conflict.

## Develop

```bash
bash tests/run.sh            # promote.sh against a fake gh and a local git remote
bash tests/install-test.sh   # the installer, into temporary projects
```

CI runs both on Ubuntu and macOS, plus shellcheck.

## Licence

MIT
