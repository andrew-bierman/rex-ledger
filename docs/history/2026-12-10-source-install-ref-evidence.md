# Verify the revision the installer selects

On December 10, the remote refs and installer logic indicated that a fresh install with `REF` unset would check out `v0.2.0` at `9a29d91f744e70ad1742dfff74911675875a40bc`. The audit checked ref resolution and installer URL reachability. Fresh-install proof is pending. GitHub `main` was at `f48331cf2fdff0ce2833f4b690fdbeca8c9caae2`. Both revisions had green hook jobs. The default release tag predates the installer CI and minimal-PATH test updates. [Published release](https://github.com/andrew-bierman/rex-ledger/releases/tag/v0.2.0) · [Tag hook job](https://github.com/andrew-bierman/rex-ledger/actions/runs/48410609603/job/148765510681) · [Main hook job](https://github.com/andrew-bierman/rex-ledger/actions/runs/48474901326/job/148907969348)

From a checkout whose `origin` is the GitHub repository, check the default branch and the highest Git version-sorted `v*` tag. If the tag list is empty, use the default branch and its `HEAD` SHA from the first command.

```sh
git ls-remote --symref origin HEAD
git -c versionsort.suffix=- ls-remote --tags --sort=-v:refname --refs origin 'refs/tags/v*' | head -n 1
```

If the second command returns a tag, set `TAG` to the short name from its second column, such as `v0.2.0` for `refs/tags/v0.2.0`. Then look up the corresponding branch and tag.

```sh
TAG=v0.2.0
git ls-remote origin "refs/heads/$TAG" "refs/tags/$TAG" "refs/tags/$TAG^{}"
```

Use the same-name branch SHA when it exists. Otherwise, use the peeled `^{}` row for an annotated tag or the ordinary tag SHA for a lightweight tag.

Compare the resulting SHA with the approved install SHA. Run the documented installer in a disposable configuration, record `git rev-parse HEAD` from the resulting plugin checkout, and tie the CI job and first-snippet proof to the same installed SHA. If the desired SHA differs from the default, record the required pin in the release evidence. [Launch gate](../ROADMAP.md#source-install-verification) · [Release runbook](../RELEASING.md#2-confirm-the-install-ref-and-prove-it-in-isolation)
