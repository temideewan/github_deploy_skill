---
name: deploy
description: Promote a GitHub pull request through the project's branch chain (for example feature -> development -> staging -> main), waiting for CI and merging at each hop. Use when the user says a PR is ready to deploy or promote to an environment ("ready for staging", "deploy #123 to prod", "ship the latest PR to production"), or wants to set up, view or change their deployment flow.
---

# Deploy (PR promotion)

This skill moves a pull request up a chain of long-lived branches, one hop at a time:

```
feature PR -> branches[0] -> branches[1] -> ... -> the environment's branch
```

At each hop the script waits for the PR's checks, stops on the first failure, merges, and checks the merge really happened. At the end it checks that the PR's code is on the target branch. The flow is defined per project in `deploy.config.json` at the repository root.

`<skill-dir>` below means the folder that contains this SKILL.md. All the work is done by `<skill-dir>/scripts/promote.sh`, a bash script that needs only `git`, `gh` and `jq`, so any agent with a shell can follow these steps.

## 1. Check the requirements (first use in a session)

```bash
bash <skill-dir>/scripts/check-deps.sh
```

If anything is missing, show the user the output and offer to run it again with `--install`, which installs `gh` and `jq` with Homebrew or apt. Don't install anything without asking. If `gh` isn't signed in, ask the user to run `gh auth login` in their own terminal. That login is interactive, so you can't run it for them.

## 2. Find the flow

```bash
bash <skill-dir>/scripts/promote.sh --describe
```

If this says no config was found, go to **Set up a flow** before deploying.

## 3. Deploy

1. **Work out the PR** from what the user said:
   - a number (`583` or `#583`);
   - a link (`https://github.com/<owner>/<repo>/pull/583`). It must be a PR in this repository;
   - nothing or "latest": pass `latest`. That's the more recent of the user's newest open, non-draft PR into `branches[0]` and their most recently merged one.

   If it's unclear which PR they mean, ask.
2. **Work out the environment** from what the user said. Use an environment name or alias from `--describe`, for example "staging" or "prod". If they named one that isn't configured, list the ones that are and ask.
3. **Confirm when needed.** The script refuses to run without `--yes` when:
   - the environment is marked `[confirm first]`; or
   - the PR is `latest` and it picks a PR that is still open, which would merge code the user didn't name.

   In those cases, run a dry run, show the user the plan (the PR, its title and each hop), and ask:

   ```bash
   bash <skill-dir>/scripts/promote.sh <pr|url|latest> <environment> --dry-run
   ```

   The dry run's first lines show the PR it picked and its head commit (`PR #583 (OPEN, head 1a2b3c4d5e6f)`). Only once the user has said yes to that plan, run it with **that PR number** (not `latest`, which could pick a different PR by now), `--yes`, and `--expect-head <head>`, so the run stops if the PR changed after the user saw it:

   ```bash
   bash <skill-dir>/scripts/promote.sh 583 <environment> --yes --expect-head 1a2b3c4d5e6f
   ```

   Otherwise, the user's request to deploy is the authorization to merge at every hop up to that environment. Don't ask again, and never go past the requested environment.
4. **Run it.** It waits on CI, which can take many minutes, so run it as a long-running or background command if your environment allows:

   ```bash
   bash <skill-dir>/scripts/promote.sh <pr|url|latest> <environment>
   ```

   **If your commands have a time limit**, add `--no-wait`. The script then does whatever can be done right away, and instead of waiting for CI or a merge queue it exits with status 3 and a `WAITING:` line saying what it's waiting for and how to continue. Tell the user, then run the command the `WAITING:` line gives a minute or two later, until it prints `DONE:` or `STOPPED:`. Always re-run with the PR number, never `latest`. Each run picks up where the last one stopped: merged PRs are skipped, open promotion PRs are reused, and up-to-date hops are skipped. Without `--no-wait`, if a run is cut off, running the same command again also continues.

   Add `--json` if you'd rather parse the result: one JSON object on stdout (`status` = `done`, `dry-run`, `waiting` or `stopped`; `message`; `pr`; `head`; `environment`; `branch`; `verified`; `hops`), with progress on stderr.
5. **When it finishes, report each hop**. If `DONE:` says `not verified` (`verified: false` in JSON), the script couldn't confirm the PR's commit on the target branch, usually because a promotion was squashed; tell the user, so they can check it there.

   Report (`HOP` lines, or `hops` in JSON): the PR number with a link, the two branches, and whether it was merged or skipped.
   - If it printed `STOPPED:`, say which PR and check failed, and include the failing check's name and link (`gh pr checks <n>`).
   - Don't retry a failed check or a blocked merge, and don't bypass checks or branch protection. Ask the user how to proceed. (Re-running after a timeout or a merge queue delay is fine: that's not a retry of a failure.)

## Set up a flow

When the project has no config, or the user wants to change it:

1. **Look at the remote branches** (`git branch -r`) and suggest a chain. Ask the user to confirm or correct:
   - **Branch chain**, in order. The first branch is where feature PRs land, for example `development`.
   - **Environments:** a name for each deployable branch (`staging -> staging`, `prod -> main`), plus any other words people use for it ("production", "live").
   - **Which environments need a confirmation** before deploying. Production usually does.
   - **Merge method** for feature PRs (`merge`, `squash` or `rebase`) and for promotion PRs. Promotions are usually `merge`, so branch histories stay related.
   - **Titles for promotion PRs.** The default `{Head}` gives "Development" for development -> staging.
2. **Write the file.** Start from `<skill-dir>/deploy.config.example.json` and save it to `<repo root>/deploy.config.json`. The full schema is in `<skill-dir>/reference.md`.
3. **Validate it**, and fix anything reported:

   ```bash
   bash <skill-dir>/scripts/promote.sh --validate
   ```

4. **Show the user the result** of `--describe`, and suggest committing the config so the whole team shares the flow.

## What the script does

- **Where it starts:** the PR may target any branch in the chain up to the target environment, so a hotfix PR into `staging` can go straight to `main`. If the PR is open, it waits for checks and merges. If it's already merged, that hop is skipped.
- **Each promotion hop** (`branch -> next branch`):
  - reuses an open PR from this repository (never a fork's), or opens one using the configured title and body;
  - waits until GitHub shows the PR at the branch's latest commit, then waits for its checks;
  - merges only that commit, then waits until GitHub reports it merged (a merge queue or auto-merge can take a while);
  - is skipped when there's nothing to promote.
- **When it stops:** at the first failed check, failed merge (for example missing approvals or branch protection), a merge that doesn't complete in time, or if the PR's code isn't on the target branch at the end.
- **When there are no checks:** if none show up within `checks.noChecksTimeoutSeconds` (default 180), the PR is treated as having none.
- **Checks that start late** (for example a workflow triggered when CI finishes): after the checks pass, it waits until the PR's latest commit is `checks.settleSeconds` old (default 30) and looks again, so a check that started in the meantime is waited for too.
- **Dry run:** `--dry-run` prints what would happen without opening or merging anything. Hops above a PR that isn't merged yet are shown as `would-open`, because the merge will give them something to promote.
