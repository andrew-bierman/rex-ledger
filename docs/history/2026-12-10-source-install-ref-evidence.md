# Verify the revision the installer selects

On December 10, the installer with `REF` unset selected `v0.2.0` at `9a29d91f744e70ad1742dfff74911675875a40bc`. GitHub `main` was at `f48331cf2fdff0ce2833f4b690fdbeca8c9caae2`. Both revisions had green hook jobs. The default release tag predates the installer CI and minimal-PATH test updates. [Published release](https://github.com/andrew-bierman/rex-ledger/releases/tag/v0.2.0) · [Tag hook job](https://github.com/andrew-bierman/rex-ledger/actions/runs/48410609603/job/148765510681) · [Main hook job](https://github.com/andrew-bierman/rex-ledger/actions/runs/48474901326/job/148907969348)

Before counting a launch gate as verified, resolve the default tag and `main` from GitHub. The check below reports the highest version-sorted `v*` tag first and peels annotated tags to their commits. The installer falls back to the default branch when the tag list is empty.

```sh
git ls-remote origin 'refs/heads/main'
git -c versionsort.suffix=- ls-remote --tags --sort=-v:refname --refs origin 'refs/tags/v*' | head -n 1
git ls-remote origin "refs/tags/$TAG" "refs/tags/$TAG^{}"
```

Set `TAG` to the tag name from the second command before running the third. Compare the tag commit with the approved install SHA. Run the documented installer in a disposable configuration, record `git rev-parse HEAD` from the resulting plugin checkout, and tie the CI job and first-snippet proof to the same installed SHA. If the desired SHA differs from the default, record the required pin in the release evidence. [Launch gate](../ROADMAP.md#source-install-verification) · [Release runbook](../RELEASING.md#2-confirm-the-install-ref-and-prove-it-in-isolation)
