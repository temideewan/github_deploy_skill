# deploy.config.json reference

The deploy skill reads its config from the first of these that exists:
1. `--config <file>`, or the `DEPLOY_CONFIG` environment variable;
2. `<repo root>/.claude/deploy.config.json`;
3. `<repo root>/deploy.config.json`.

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
    "registerDelaySeconds": 10
  }
}
```

| Field | Required | Default | Meaning |
|---|---|---|---|
| `version` | no | `1` | Schema version. |
| `remote` | no | `origin` | Git remote used to compare branches. |
| `branches` | **yes** | — | The chain, in order. `branches[0]` is where feature PRs land. At least two entries, no duplicates. |
| `environments` | **yes** | — | Environment name → `{ branch, aliases?, confirm? }`. |
| `environments.<name>.branch` | **yes** | — | The branch this environment deploys from. Must be in `branches`, and not `branches[0]`. |
| `environments.<name>.aliases` | no | `[]` | Other words for this environment. Matching ignores case. Names and aliases must be unique across environments. |
| `environments.<name>.confirm` | no | `false` | When `true`, the skill shows a dry run and asks before deploying. |
| `mergeMethod` | no | `merge` | How the feature PR is merged: `merge`, `squash` or `rebase`. |
| `promotionMergeMethod` | no | `mergeMethod` | How promotion PRs are merged. Keep `merge` unless your team squashes on purpose: squashing a promotion makes the branches' histories diverge, and later promotions then conflict. |
| `promotionPr.title` | no | `{Head}` | Title template for promotion PRs. |
| `promotionPr.titles` | no | `{}` | A per-target-branch title (keyed by the base branch), overriding `title`. |
| `promotionPr.body` | no | see above | Body template for promotion PRs. |
| `checks.waitForChecks` | no | `true` | `false` merges without waiting for CI. Branch protection still applies. |
| `checks.noChecksTimeoutSeconds` | no | `180` | How long to wait for checks to appear before treating a PR as having none. |
| `checks.pollIntervalSeconds` | no | `30` | How often `gh pr checks --watch` polls. |
| `checks.registerDelaySeconds` | no | `10` | The pause after opening a promotion PR, so CI can register its checks. |

## Template placeholders

| Placeholder | Value |
|---|---|
| `{head}` / `{Head}` | Source branch / the same, capitalised |
| `{base}` / `{Base}` | Target branch / the same, capitalised |
| `{pr}` | The feature PR's number |
| `{title}` | The feature PR's title |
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
