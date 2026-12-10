---
name: deploy
description: Promote a GitHub pull request through the project's branch chain (for example feature -> development -> staging -> main), waiting for CI and merging at each hop. Use when the user says a PR is ready to deploy or promote to an environment ("ready for staging", "deploy #123 to prod", "ship the latest PR to production"), or wants to set up, view or change their deployment flow.
---

# Deploy (PR promotion)

This skill moves a pull request up a chain of long-lived branches, one hop at a time:

```
feature PR -> branches[0] -> branches[1] -> ... -> the environment's branch
```

At each hop it waits for the PR's checks, stops on the first failure, and merges. The flow is defined per project in `.claude/deploy.config.json`. `<skill-dir>` below means this skill's base directory, shown when the skill loads.

## 1. Check the requirements (first use in a session)

```bash
bash <skill-dir>/scripts/check-deps.sh
```

If anything is missing, show the user the output and offer to run it again with `--install`, which installs `gh` and `jq` with Homebrew or apt. Don't install anything without asking. If `gh` isn't signed in, ask the user to run `! gh auth login`. That login is interactive, so they must run it themselves.

## 2. Find the flow

```bash
bash <skill-dir>/scripts/promote.sh --describe
```

If this says no config was found, go to **Set up a flow** before deploying.

## 3. Deploy

1. **Work out the PR** from what the user said:
   - a number (`583` or `#583`);
   - a link (`https://github.com/<owner>/<repo>/pull/583`);
   - nothing or "latest": pass `latest`. That's their most recent open PR into `branches[0]`, falling back to their most recent merged one.

   If it's unclear which PR they mean, ask.
2. **Work out the environment** from what the user said. Use an environment name or alias from `--describe`, for example "staging" or "prod". If they named one that isn't configured, list the ones that are and ask.
3. **Confirm when the config says to.** If the environment is marked `[confirm first]`, show the plan and get a yes before running:

   ```bash
   bash <skill-dir>/scripts/promote.sh <pr|url|latest> <environment> --dry-run
   ```

   Otherwise, the user's request to deploy is the authorization to merge at every hop up to that environment. Don't ask again, and never go past the requested environment.
4. **Run it in the background.** It waits on CI, which can take minutes:

   ```bash
   bash <skill-dir>/scripts/promote.sh <pr|url|latest> <environment>
   ```

5. **When it finishes, report each `HOP` line:** the PR number with a link, the two branches, and whether it was merged or skipped.
   - If it printed `STOPPED:`, say which PR and check failed, and include the failing check's name and link (`gh pr checks <n>`).
   - Don't retry, and don't bypass checks or branch protection. Ask the user how to proceed.

## Set up a flow

When the project has no config, or the user wants to change it:

1. **Look at the remote branches** (`git branch -r`) and suggest a chain. Ask the user to confirm or correct:
   - **Branch chain**, in order. The first branch is where feature PRs land, for example `development`.
   - **Environments:** a name for each deployable branch (`staging -> staging`, `prod -> main`), plus any other words people use for it ("production", "live").
   - **Which environments need a confirmation** before deploying. Production usually does.
   - **Merge method** for feature PRs (`merge`, `squash` or `rebase`) and for promotion PRs. Promotions are usually `merge`, so branch histories stay related.
   - **Titles for promotion PRs.** The default `{Head}` gives "Development" for development -> staging.
2. **Write the file.** Start from `<skill-dir>/deploy.config.example.json` and save it to `<repo root>/.claude/deploy.config.json`. The full schema is in `<skill-dir>/reference.md`.
3. **Validate it**, and fix anything reported:

   ```bash
   bash <skill-dir>/scripts/promote.sh --validate
   ```

4. **Show the user the result** of `--describe`, and suggest committing the config so the whole team shares the flow.

## What the script does

- **Where it starts:** the PR may target any branch in the chain up to the target environment, so a hotfix PR into `staging` can go straight to `main`. If the PR is open, it waits for checks and merges. If it's already merged, that hop is skipped.
- **Each promotion hop** (`branch -> next branch`):
  - reuses an open PR, or opens one using the configured title and body;
  - waits for its checks, then merges it;
  - is skipped when there's nothing to promote.
- **When it stops:** at the first failed check or failed merge, for example on missing approvals or branch protection.
- **When there are no checks:** if none show up within `checks.noChecksTimeoutSeconds` (default 180), the PR is treated as having none.
- **Dry run:** `--dry-run` prints what would happen without opening or merging anything.
