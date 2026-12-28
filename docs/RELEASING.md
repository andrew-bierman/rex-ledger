# Releasing Rex Ledger

Tags and GitHub releases are automatic: see [Releasing](../CONTRIBUTING.md#releasing). The steps below cover verification, install and recovery.

Rex Ledger currently ships as a source-installed Rex plugin. Install it from the Git checkout described in the [README](../README.md#install). Tags and GitHub releases from v0.1.0 through v0.2.11 exist; per [CONTRIBUTING.md](../CONTRIBUTING.md#releasing), qualifying merges to `main` trigger automatic tagging and releasing. The [CI workflow](../.github/workflows/ci.yml) runs luacheck, the Bash checks and the isolated Rex suite (`scripts/e2e`) on PRs and pushes to `main`. The repository provides no Apple or TestFlight distribution workflow.

## 1. Verify and merge the release candidate

The publisher prepares the private PR with the verified onboarding change, roadmap and runbook. Include any further fix the [launch queue](ROADMAP.md#launch-order) identifies as required.

1. Run the following from the candidate checkout with a disposable SSD-backed test home, Bash 5 and Python 3.9+. Put a Rex build that supports `rex server run --no-fs` on `PATH`. Full smoke passed on Linux with Rex 1.0.2-preview.1 (API 37). The workflow runs the syntax, hook and `scripts/e2e` commands. The `--restart-only` and `--blank-enter-only` modes run locally.

   ```sh
   rex server run --no-fs --help
   bash -n hooks/ledger.sh
   bash -n tests/smoke.sh
   bash tests/hook.sh
   mkdir -p "$HOME/.cache/rex-test"
   TMPDIR="$HOME/.cache/rex-test" bash tests/smoke.sh
   TMPDIR="$HOME/.cache/rex-test" bash tests/smoke.sh --restart-only
   env -u TMPDIR bash tests/smoke.sh --blank-enter-only
   ```

2. Check the PR's latest head and its CI. Require successful `hook` and `factory-proof` jobs from `CI` and any other required checks. Repeat after a head update. A green baseline run establishes the baseline revision's status.

   ```sh
   gh pr view PR_NUMBER --json headRefOid,mergeStateStatus,reviewDecision
   gh pr checks PR_NUMBER
   ```

3. Route the green PR to an authorized merger. Record its canonical merged URL, tested head SHA and resulting `main` SHA in the rig with bead `rxl-nopb`. Keep the gate pending with its owner and exact failing check, needed review or access blocker until a merge is verified.

## 2. Confirm the install ref and prove it in isolation

The release owner in `rxl-aqlu` confirms the distribution ref after the required merges. For source installs, resolve the merged `main` revision and have Andrew confirm the exact commit to distribute. Check CI on that merged revision, then use a fresh checkout of the confirmed SHA for the tests above. Record the current and previous verified install SHAs in the rig.

1. From the fresh checkout, record `git rev-parse HEAD`. Run the preflight commands in step 1, including full, restart-only and blank-Enter smoke.
2. Record the Rex build, API revision, Bash version and result printed by the smoke runs. Full smoke installs the plugin in the disposable config, checks and reloads it, verifies all seven actions and retrieves the first snippet. Record the shared command ID from `ledger_list` and `ledger_output` and the exact output line `ledger-snippet-check`. Record that each run leaves zero sessions and that the stopped socket refuses CLI connections. Keep host details, paths and raw recorder data in the private rig.
3. If an approved isolated Rex client is available, use the [first-snippet palette flow](../README.md#try-it) there and record the result and command ID.

Once Andrew confirms the source revision, users with an existing plugin clone can fetch it and check out the approved SHA. Replace `VERIFIED_SHA` with the recorded release SHA.

```sh
plugin_dir="$HOME/.config/rex/plugins/rex-ledger"
git -C "$plugin_dir" fetch origin main
git -C "$plugin_dir" checkout --detach VERIFIED_SHA
git -C "$plugin_dir" rev-parse HEAD
rex config check
rex config reload
```

If the release regresses, keep go-live pending and record the affected SHA and failing check. The release owner can restore the previous verified checkout using the same commands and repeat the first-snippet check. Retry distribution after the fix merges and the replacement SHA passes preflight.

## 3. Record the go-live decision

| Gate | Owner | Status at roadmap delivery |
| --- | --- | --- |
| Latest-head CI and merged PR | Publisher and authorized merger | Pending. Record the successful required checks and merged PR URL under `rxl-nopb`. |
| Confirmed source ref and disposable preflight | Release owner | Pending the required merges. Record the exact install SHA and passing checks under `rxl-aqlu`. |
| Go-live | Andrew | Pending CI, merges and preflight. Confirm the install SHA and approve use of the verified source revision. |
