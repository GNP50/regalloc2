# upstream-sync

This fork follows its upstream automatically, but only takes upstream changes
that do not cause regressions for the branches listed in `config.sh`.

## What it does on every run

1. The default branch (a mirror of upstream plus this workflow) merges the
   upstream branch it follows.
2. For every branch in `BRANCHES` (`fork-branch:upstream-branch`):
   - it checks that the branch as it is passes `test_cmd`, and measures the
     metrics (if any) as the baseline;
   - it tries the newest upstream commit: merge without conflicts, `test_cmd`,
     `consumer_check` (e.g. Pangolin built against this fork) and metrics no
     worse than `METRIC_TOLERANCE` percent;
   - if that fails it binary-searches the upstream history for the newest
     commit that passes, within `MAX_TRIES` attempts;
   - it merges the newest good commit with a merge commit and pushes.
3. Upstream commits that would cause a regression are held back. The run is
   marked failed so GitHub notifies you, and the run summary says which
   upstream commit was refused and why. The next run tries again.

Nothing is rebased or force-pushed, so commits pinned elsewhere (for example
`rev = "..."` in a Cargo.toml) stay reachable.

## One-time setup

- **Enable Actions** in this fork: Actions tab, "I understand my workflows, go
  ahead and enable them". GitHub disables workflows in forks until you do.
- **Secret `SYNC_TOKEN`** (Settings, Secrets and variables, Actions): a
  personal access token with *Contents: read and write* and *Workflows: read
  and write* on this repository. The default `GITHUB_TOKEN` cannot push merges
  that touch upstream's `.github/workflows` files, which happens often.
- **Secret `PANGOLIN_TOKEN`** (only where `consumer_check` builds Pangolin): a
  token with *Contents: read* on `depugscompany/pangolin`. Without it the
  Pangolin check is skipped.

The first run disables upstream's own workflows in this fork, so the merges
pushed here do not start upstream's whole CI. Set the repository variable
`KEEP_UPSTREAM_WORKFLOWS=true` to keep them.

## Running it by hand

Actions, upstream-sync, "Run workflow". Tick "Test only" to see what would be
merged without pushing anything. Locally: `DRY_RUN=1 bash .github/upstream-sync/sync.sh`.
