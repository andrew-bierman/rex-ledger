# Rex Ledger go-live roadmap

**Preview. Go-live is pending.** Onboarding documentation has merged. The next slice resolves the partial-record evidence, publishes this roadmap, and proves a fresh install from the source revision Andrew approves. Andrew owns the go-live decision. The requested target is 8 AM Mountain Time, with the calendar date still open.

## What ships today

The interactive Bash hook records command lines, working directories, exits, durations and Rex pane identifiers as local JSONL. The Ledger palette searches those records and can put a command on a prompt, run it after confirmation, jump to a live pane or show its output. The separately started recorder captures output at prompt boundaries. [Actions](../README.md#actions) · [Configuration](../README.md#configuration)

Records depend on shell history eligibility and the hook being loaded. Output depends on a listening recorder and is limited to the tail of scrollback, 4,000 bytes by default. Commands completed while the recorder is down keep their command rows. Capture resumes for new commands after the recorder restarts. Redaction is best effort. The current compatibility evidence covers Bash 5.3 on Linux and macOS. The tests exercise the palette logic with a stubbed picker. [Limitations](../README.md#limitations-and-what-is-untested) · [Secrets and privacy](../README.md#secrets-and-privacy) · [Recorder recovery](https://github.com/andrew-bierman/rex-ledger/pull/6)

## First snippet

Follow [Install](../README.md#install) and [Record and find your first snippet](../README.md#record-and-find-your-first-snippet). Use a fresh interactive Bash pane, load the Ledger hook and wait for the recorder to report `listening`. Run:

```sh
printf '%s\n' ledger-snippet-check
```

In the Ledger palette, search for the `printf` command and choose **Show recorded output**. The pager should show a complete line reading `ledger-snippet-check`. The CLI equivalent gets the record ID from `ledger_list` and checks the same ID and a complete marker line in `ledger_output`. The README has separate checks for a missing row and a missing snippet.

The onboarding worker verified this path at `cfb09f904a6b90762dbc50bb09e06dfb85aef46b` with Rex 1.0.2-preview.1 (API 37), Bash 5.3 and Linux. A disposable config reloaded with all seven Ledger actions. Both actions returned the same synthetic record ID and the output contained the exact marker line. Full smoke, recorder restart and the unset-`TMPDIR` blank-Enter check passed. The private fixture ended with no sessions and its socket refused connections after shutdown. Rig bead `rxl-t2tv` records the proof. The onboarding documentation merged in December 2026. [Onboarding PR](https://github.com/andrew-bierman/rex-ledger/pull/7)

## Launch order

The December 10, 2026 inventory started from GitHub `main` at `f48331cf2fdff0ce2833f4b690fdbeca8c9caae2`. The baseline's `Release checks / hook` job passed. GitHub listed zero open issues, milestones and PRs. The blank-Enter fix and recorder-restart proof have merged. The old blank-Enter tracker `rxl-irk` still appears open in the rig. Resolve existing rig references with `gc bd show <id>` in `rex-ledger`. [Baseline commit](https://github.com/andrew-bierman/rex-ledger/commit/f48331cf2fdff0ce2833f4b690fdbeca8c9caae2) · [Baseline hook](https://github.com/andrew-bierman/rex-ledger/actions/runs/48474901326/job/148907969348) · [Blank-Enter fix](https://github.com/andrew-bierman/rex-ledger/pull/5) · [Recorder recovery](https://github.com/andrew-bierman/rex-ledger/pull/6)

1. [Partial final JSONL recovery](#partial-final-jsonl-recovery)
2. [Roadmap publication](#roadmap-publication)
3. [Source-install verification](#source-install-verification)
4. [Go-live decision](#go-live-decision)

The queue recheck found zero distinct, immediately runnable new launch blockers, three short of the minimum. The existing recovery bead covers the partial-record check, this slice covers roadmap publication, and source-install verification awaits a current assignee. The closed handoff in `rxl-aqlu` records the earlier release work.

### Partial final JSONL recovery

The recovery owner is tracked in `rxl-asv`. Use disposable ledger data and the recorder restart fixture. The merged minimal-PATH test covers a malformed row followed by valid entries and checks that forgetting an entry preserves the malformed row. Record how an interrupted final record behaves across restart. If the result requires a launch-blocking fix, merge the focused regression and fix with green CI before confirming the distribution revision. [Minimal-PATH test changes](https://github.com/andrew-bierman/rex-ledger/pull/13)

### Roadmap publication

The publisher and authorized merger own this gate. Publication can proceed alongside the recovery check. Record the latest tested PR head, successful `Release checks / hook` and any other required checks, canonical merged PR URL, and resulting `main` SHA. After the merge, verify the roadmap anchors and linked history note on `main`. The first onboarding and runbook publication is already recorded under `rxl-nopb`. [Prior publication PR](https://github.com/andrew-bierman/rex-ledger/pull/7)

### Source-install verification

The current verification assignee is pending. The earlier `rxl-aqlu` handoff is closed. After the required merges, Andrew confirms the exact source SHA before the release owner checks CI and runs isolated install and smoke verification on that SHA. GitHub currently publishes `v0.1.0` and `v0.2.0`. The December 10 ref audit and installer logic indicate an expected fresh checkout of `v0.2.0` at `9a29d91f744e70ad1742dfff74911675875a40bc` with `REF` unset. That SHA passed its hook job and precedes the installer CI and minimal-PATH test changes on current `main`. Check the documented install path against the approved SHA in a fresh checkout and record any required pin. [Installer instructions](../README.md#install) · [Published default release](https://github.com/andrew-bierman/rex-ledger/releases/tag/v0.2.0) · [Tag SHA hook](https://github.com/andrew-bierman/rex-ledger/actions/runs/48410609603/job/148765510681) · [Installer CI](https://github.com/andrew-bierman/rex-ledger/pull/11)

Record the installed SHA, Rex and Bash versions, all seven actions, matching `ledger_list` and `ledger_output` IDs, the complete `ledger-snippet-check` line, the isolated smoke results, zero remaining fixture sessions and a refused connection to the stopped fixture socket. Record the previous verified SHA for rollback. An approved isolated Rex client can supplement the automated picker coverage. [Release runbook](RELEASING.md#2-confirm-the-install-ref-and-prove-it-in-isolation)

### Go-live decision

Andrew confirms the calendar date and records the go-live decision after the roadmap merge and isolated source-install proof. [Decision in the release runbook](RELEASING.md#3-record-the-go-live-decision)

See the [source-install verification note](history/2026-12-10-source-install-ref-evidence.md) for the revision check used in this audit. Longer-term design ideas live in the [design roadmap](DESIGN.md#roadmap-not-built).
