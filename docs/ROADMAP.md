# Rex Ledger go-live roadmap

**Preview. Go-live is pending.** The verified first-snippet change still needs a green PR and merge. Release verification then needs to identify the source revision users should install and repeat the install and smoke checks from that revision. Andrew owns the go-live decision. The requested target is 8 AM Mountain Time, with the calendar date still open.

## What ships today

The interactive Bash hook records command lines, working directories, exits, durations and Rex pane identifiers as local JSONL. The Ledger palette searches those records and can put a command on a prompt, run it after confirmation, jump to a live pane or show its output. The separately started recorder captures output at prompt boundaries. [Actions](../README.md#actions) · [Configuration](../README.md#configuration)

Records depend on shell history eligibility and the hook being loaded. Output depends on a listening recorder and is limited to the tail of scrollback, 4,000 bytes by default. Commands completed while the recorder is down keep their command rows. Capture resumes for new commands after the recorder restarts. Redaction is best effort. The current compatibility evidence covers Bash 5.3 on Linux and macOS. The tests exercise the palette logic with a stubbed picker. [Limitations](../README.md#limitations-and-what-is-untested) · [Secrets and privacy](../README.md#secrets-and-privacy) · [Recorder recovery](https://github.com/andrew-bierman/rex-ledger/pull/6)

## First snippet

Follow [Install](../README.md#install) and [Record and find your first snippet](../README.md#record-and-find-your-first-snippet). Use a fresh interactive Bash pane, load the Ledger hook and wait for the recorder to report `listening`. Run:

```sh
printf '%s\n' ledger-snippet-check
```

In the Ledger palette, search for the `printf` command and choose **Show recorded output**. The pager should show a complete line reading `ledger-snippet-check`. The CLI equivalent gets the record ID from `ledger_list` and checks the same ID and a complete marker line in `ledger_output`. The README has separate checks for a missing row and a missing snippet.

The onboarding worker verified this path at `cfb09f904a6b90762dbc50bb09e06dfb85aef46b` with Rex 1.0.2-preview.1 (API 37), Bash 5.3 and Linux. A disposable config reloaded with all seven Ledger actions. Both actions returned the same synthetic record ID and the output contained the exact marker line. Full smoke, recorder restart and the unset-`TMPDIR` blank-Enter check passed. The private fixture ended with no sessions and its socket refused connections after shutdown. The proof is recorded in rig bead `rxl-t2tv`.

## Launch order

Resolve queue IDs with `gc bd show <id>` in the `rex-ledger` rig. The baseline audit is `rxl-beua`. The queue reconciliation in `rxl-dxaa` found zero distinct new launch items against a target of three to six. The existing queue covers the remaining work.

| Order | Owner | Evidence and exit gate |
| --- | --- | --- |
| 1. Baseline and PR triage | Baseline owner · `rxl-beua` | GitHub `main` at `97467518d3a51d21c1b6ab774b2d752c77d9e3c9` passed the hook job. PR #5 resolved blank-Enter association and PR #6 added recorder recovery proof. Refresh the baseline after launch merges. |
| 2. First-snippet onboarding | Onboarding owner · `rxl-t2tv` | The disposable install, CLI retrieval and regression runs passed locally. Incorporate the verified onboarding revision in the merge candidate. |
| 3. Queue reconciliation | Queue owner · `rxl-dxaa` | Reused the existing rollout beads. `rxl-irk` still tracks the already merged blank-Enter fix. `rxl-asv` owns the remaining partial final JSONL record test. If it identifies a launch-blocking fix, merge it and include it in the verified distribution revision. |
| 4. Roadmap and runbook publication | Publisher and authorized merger · `rxl-nopb` | Pending. Verify `Release checks / hook` and any additional required checks on the latest PR head, merge through the authorized private PR, and record the merged PR URL in the rig. |
| 5. Distribution verification | Release owner · `rxl-aqlu` | Pending. Confirm the source-install ref after required merges, verify CI, and prove fresh install, marker retrieval and private fixture teardown from that ref. Follow the [release runbook](RELEASING.md). |

The fixture lesson is tracked alongside the roadmap in `rxl-hml2`. A real palette run can supplement the automated result when an approved isolated client is available.

The baseline work and launch queue were checked on 2026-12-07. [Baseline revision](https://github.com/andrew-bierman/rex-ledger/tree/97467518d3a51d21c1b6ab774b2d752c77d9e3c9) · [Baseline hook result](https://github.com/andrew-bierman/rex-ledger/actions/runs/47564212139/job/145812178579) · [PR #5](https://github.com/andrew-bierman/rex-ledger/pull/5) · [PR #6](https://github.com/andrew-bierman/rex-ledger/pull/6)

Longer-term design ideas live in the [design roadmap](DESIGN.md#roadmap-not-built).
