# github-deploy: an agent skill for promoting pull requests

Tell your coding agent **"deploy #123 to staging"** and it moves the pull request up your branch chain, one hop at a time. At each hop it waits for CI, stops on the first failure, merges, and checks the merge really landed.

```
feature PR ──▶ development ──▶ staging ──▶ main
               (merge #123)    (open/merge   (open/merge
                               "Development") "Staging")
```

You define the chain once per project in `deploy.config.json`: the branches, the environment names, which environments need a confirmation, merge methods, and PR titles. Your agent can write the config for you by asking a few questions.

It's a standard [Agent Skill](https://agentskills.io) (a `SKILL.md` with `name` and `description`, plus scripts), so it works with Claude Code, OpenAI Codex, Gemini CLI, Cursor, GitHub Copilot and any other agent that reads skills. The work is done by one bash script that needs only `git`, `gh` and `jq`, so an agent without skill support (or a person, or CI) can run it too.

## Install

**Into one project** (run inside the project's git repository):

```bash
curl -fsSL https://raw.githubusercontent.com/temideewan/github_deploy_skill/main/install.sh | bash -s -- --agent claude
```

Pick your agents with `--agent`, comma-separated:

| `--agent` | Installs to (project) | With `--user` | For |
|---|---|---|---|
| `claude` (default) | `.claude/skills/deploy` | `~/.claude/skills/deploy` | Claude Code |
| `codex` / `agents` | `.agents/skills/deploy` | `~/.agents/skills/deploy` | Codex; also read by Gemini CLI, Cursor and Copilot |
| `gemini` | `.gemini/skills/deploy` | `~/.gemini/skills/deploy` | Gemini CLI |
| `cursor` | `.cursor/skills/deploy` | `~/.cursor/skills/deploy` | Cursor |
| `copilot` | `.github/skills/deploy` | `~/.copilot/skills/deploy` | GitHub Copilot |
| `agents-md` | a section in `AGENTS.md` pointing at the skill | — | agents that read `AGENTS.md` but not skills |

For a team on several agents, `--agent agents` covers most of them with one folder. Some agents read more than one folder (Cursor and Copilot also read `.claude/skills`), so installing into several may list the skill twice.

**For every project:**

```bash
curl -fsSL https://raw.githubusercontent.com/temideewan/github_deploy_skill/main/install.sh | bash -s -- --user --agent codex
```

**As a Claude Code plugin:**

```
/plugin marketplace add temideewan/github_deploy_skill
/plugin install github-deploy@github-deploy-skill
```

The installer:
- copies the skill into each agent's skills folder;
- checks the requirements and tells you how to install anything missing. With `--install-deps` it installs `gh` and `jq` itself, using Homebrew or apt;
- for a project install, writes a starting `deploy.config.json` at the repository root from the branches it finds on the remote (for example `develop`, `qa`, `main`) and prints the flow, so you can check it. If it can't find a chain it writes the example and lists the branches that don't exist.

| Option | |
|---|---|
| `--agent LIST` | Agents to install for (see above). Default `claude` |
| `--project DIR` | Install into the git repository `DIR` instead of the current one |
| `--user` | Install for all projects |
| `--name NAME` | A different skill name, e.g. `--name ship` (useful if you already have a `deploy` skill) |
| `--force` | Replace an existing install. An existing config is always kept. |
| `--install-deps` | Install missing `gh` and `jq` |
| `--no-config` | Don't create a config |
| `--remote NAME` | The git remote to read branches from (default `origin`) |
| `--ref REF` | Install from a branch or tag (default `main`) |

### Requirements

- `git`
- [GitHub CLI](https://cli.github.com) `gh` 2.29 or later, signed in (`gh auth login`)
- [`jq`](https://jqlang.github.io/jq/) 1.6 or later
- bash 3.2 or later (the version that ships with macOS is fine)

To check them yourself: `bash <skills folder>/deploy/scripts/check-deps.sh`.

## Use

Ask your agent:

- "deploy #123 to staging"
- "https://github.com/acme/app/pull/123 is ready for prod"
- "ship my latest PR to production". "Latest" is the more recent of your newest open, non-draft PR into the first branch and your most recently merged one.
- "set up my deploy flow" / "change the deploy flow so QA comes before staging"

What happens on a deploy:
- **Environments marked `confirm`** (production in the default config): the agent first shows a dry run and asks. The script itself refuses to deploy there without `--yes`, so an agent that skips the step can't deploy by accident.
- **`latest` that picks an open PR** also needs `--yes`, since it would merge a PR you didn't name.
- **Any other environment:** asking to deploy is the go-ahead, so it runs without a further question.
- **It reports each hop:** the PR, the two branches, and whether it was merged or skipped.
- **On a failed check, a blocked merge, or a merge that didn't land**, it stops and says which PR and which check. It never bypasses checks or branch protection.
- **If it's interrupted** (a timeout, a slow merge queue), running the same command again picks up where it stopped. Agents whose commands have a time limit use `--no-wait`: the script returns straight away with `WAITING:` (exit 3) instead of blocking on CI, and the agent runs it again later.

You can also run the script yourself, or from CI:

```bash
S=.agents/skills/deploy/scripts               # or wherever you installed it
bash $S/promote.sh --describe                 # show the flow
bash $S/promote.sh --validate                 # check the config
bash $S/promote.sh 123 prod --dry-run         # what would happen
bash $S/promote.sh 123 prod --yes --expect-head 1a2b3c4  # do it (prod needs --yes; stop if the PR changed)
bash $S/promote.sh 123 staging --json         # machine-readable result on stdout
bash $S/promote.sh 123 staging --no-wait      # don't block; exit 3 while CI runs, re-run to continue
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
- **When there's nothing to promote**, the hop is skipped. **When a promotion PR is already open** in this repository, it's reused.

The config lives at `<repo root>/deploy.config.json`. Configs from earlier versions at `.claude/deploy.config.json` are still read. [`skills/deploy/reference.md`](skills/deploy/reference.md) has every field (CI wait times, merge-queue timeout, per-branch PR titles, template placeholders) and example flows.

## How it works

`skills/deploy/scripts/promote.sh` does the work with git and the GitHub CLI:
1. **The feature PR:** wait for its checks to appear and pass (read from the PR's check rollup, so it works the same on every supported `gh`). If no checks appear within `checks.noChecksTimeoutSeconds` (default 180), it's treated as having none; with `checks.waitForChecks: false` it doesn't wait at all (branch protection still applies). Then merge exactly the commit that was checked (`gh pr merge --match-head-commit`), and wait until GitHub reports it merged. That covers merge queues and auto-merge.
2. **Each promotion hop** (`branch -> next branch`):
   - fetch both branches and compare them; skip the hop if there's nothing to promote;
   - reuse an open PR from this repository (never a fork's), or open one;
   - wait until GitHub shows the PR at the branch's latest commit, so the checks are for that commit;
   - wait for its checks, merge, and wait until it's merged.
   Once checks pass, it waits `checks.settleSeconds` from when it first saw them pass, then reads them again. A check that starts late (such as a `workflow_run` workflow) is waited for if it shows up within that window; one that registers after it isn't, so raise `checks.settleSeconds` if yours start later.
3. **At the end**, check that the feature PR's merge commit is on the target branch (asking GitHub when the clone is shallow). If a promotion was squashed, that can't be traced, and `DONE` says it's not verified.

Promotion PRs use merge commits by default. Squashing them makes the long-lived branches' histories diverge, so later promotions conflict. With squashed promotions, the final check can't trace the commit, so `DONE` is marked not verified.

## Develop

```bash
bash tests/run.sh            # promote.sh against a fake gh that merges into a local git remote
bash tests/install-test.sh   # the installer, into temporary projects, for each agent
```

CI runs both on Ubuntu and macOS, plus shellcheck.

## Licence

MIT
