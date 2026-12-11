# deploy.config.json reference

The deploy skill reads its config from:
1. `--config <file>`, or the `DEPLOY_CONFIG` environment variable, if given;
2. otherwise `<repo root>/deploy.config.json`, or `<repo root>/.claude/deploy.config.json` (where older versions put it). If both exist, the script stops and asks you to keep one.

Unknown fields are reported as errors, so a typo like `mergeMetod` doesn't silently fall back to a default.

```json
{
  "version": 1,
  "remote": "origin",
  "branches": ["development", "staging", "main"],
  "environments": {
    "staging": { "branch": "staging", "aliases": ["stage"] },
    "prod": { "branch": "main", "aliases": ["production", "live"], "confirm": true }
  },
  "mergeMethod": "merge",
  "promotionMergeMethod": "merge",
  "promotionPr": {
    "title": "{Head}",
    "titles": { "main": "Release to production" },
    "body": "Promote `{head}` to `{base}`. Includes #{pr} ({title})."
  },
  "checks": {
    "waitForChecks": true,
    "noChecksTimeoutSeconds": 180,
    "pollIntervalSeconds": 30,
    "registerDelaySeconds": 10,
    "mergeTimeoutSeconds": 3600,
    "headSyncTimeoutSeconds": 120,
    "settleSeconds": 30,
    "checksTimeoutSeconds": 7200
  }
}
```

| Field | Required | Default | Meaning |
|---|---|---|---|
| `version` | no | `1` | Schema version. |
| `remote` | no | `origin` | Git remote used to compare branches. Letters, digits, `.`, `_` and `-`. |
| `branches` | **yes** | — | The chain, in order. `branches[0]` is where feature PRs land. At least two entries, no duplicates, each a valid git branch name. |
| `environments` | **yes** | — | Environment name → `{ branch, aliases?, confirm? }`. |
| `environments.<name>.branch` | **yes** | — | The branch this environment deploys from. Must be in `branches`, and not `branches[0]`. |
| `environments.<name>.aliases` | no | `[]` | Other words for this environment. Matching ignores case. Names and aliases must be unique across environments. |
| `environments.<name>.confirm` | no | `false` | `true` or `false`. When `true`, the script refuses to deploy without `--yes`: the agent shows a dry run and asks first. |
| `mergeMethod` | no | `merge` | How the feature PR is merged: `merge`, `squash` or `rebase`. |
| `promotionMergeMethod` | no | `mergeMethod` | How promotion PRs are merged. Keep `merge` unless your team squashes on purpose: squashing a promotion makes the branches' histories diverge, and later promotions then conflict. |
| `promotionPr.title` | no | `{Head}` | Title template for promotion PRs. |
| `promotionPr.titles` | no | `{}` | A per-target-branch title (keyed by the base branch), overriding `title`. |
| `promotionPr.body` | no | see above | Body template for promotion PRs. |
| `checks.waitForChecks` | no | `true` | `false` merges without waiting for CI. Branch protection still applies. |
| `checks.noChecksTimeoutSeconds` | no | `180` | How long to wait for checks to appear before treating a PR as having none. |
| `checks.pollIntervalSeconds` | no | `30` | How often to poll GitHub (checks, merge state). At least 1. |
| `checks.registerDelaySeconds` | no | `10` | The pause after opening a promotion PR (or moving its branch), so CI can register its checks. |
| `checks.mergeTimeoutSeconds` | no | `3600` | How long to wait for a PR to show as merged after asking to merge it, for example while it's in a merge queue. When it runs out, the script stops; run the same command again once the PR has merged. |
| `checks.settleSeconds` | no | `30` | Once every check has passed, wait this long after first seeing them pass, then read them again before merging. This catches checks that start only after others finish, such as `workflow_run` workflows. Raise it if yours start later. |
| `checks.checksTimeoutSeconds` | no | `7200` | How long checks may stay running before the script stops. |
| `checks.headSyncTimeoutSeconds` | no | `120` | How long to wait for GitHub to show a reused promotion PR at its branch's new commit, so its checks are for that commit. |

## Command line

```
promote.sh <pr-number | pr-url | latest> <environment> [--dry-run] [--yes] [--json] [--no-wait] [--expect-head SHA] [--config FILE]
promote.sh --describe | --validate [--config FILE]
```

| Option | |
|---|---|
| `--dry-run` | Print the plan; open and merge nothing. |
| `--yes` | Needed for an environment with `confirm: true`, and when `latest` picks a PR that is still open. |
| `--expect-head SHA` | Stop unless the PR's head commit starts with `SHA` (the dry run shows it). Ties a confirmation to the code the user saw. |
| `--no-wait` | Don't block on CI, a merge queue or GitHub catching up: do what can be done now, then exit 3 with a `WAITING:` line. Run the same command again later to continue. For agents and CI steps with a time limit. |
| `--json` | Print one JSON object on stdout at the end: `status` (`done`, `dry-run`, `waiting` or `stopped`), `message`, `pr`, `head` (the PR's head commit), `environment`, `branch`, `dryRun`, `verified` and `hops` (`pr`, `head`, `base`, `result`). `verified` is `true` when the PR's merge commit was found on the target branch, and `false` when that couldn't be checked, for example because a promotion was squashed (by the config, or by a merge queue's own setting). Progress goes to stderr. |

Exit status is 0 on success, 1 when it stops, and 3 when `--no-wait` returns before it's finished. Running the same command again picks up where it left off; with `latest`, re-run with the PR number it picked instead.

## Template placeholders

| Placeholder | Value |
|---|---|
| `{head}` / `{Head}` | Source branch / the same, capitalised |
| `{base}` / `{Base}` | Target branch / the same, capitalised |
| `{pr}` | The feature PR's number |
| `{title}` | The feature PR's title, inserted as is: placeholders inside it are not expanded |
| `{env}` | The environment being deployed to |

## Example flows

Two branches, with every PR deployed straight to production:

```json
{
  "branches": ["main", "production"],
  "environments": { "prod": { "branch": "production", "aliases": ["live"], "confirm": true } }
}
```

GitFlow-style, with a QA environment:

```json
{
  "branches": ["develop", "qa", "release", "main"],
  "environments": {
    "qa": { "branch": "qa" },
    "uat": { "branch": "release", "aliases": ["release"] },
    "prod": { "branch": "main", "aliases": ["production"], "confirm": true }
  },
  "mergeMethod": "squash",
  "promotionMergeMethod": "merge"
}
```
