# Development

```sh
git clone https://github.com/andrew-bierman/rex-ledger && cd rex-ledger
mise trust
mise run check   # rex config check tests/config.lua
mise run test    # hook tests, then a smoke test in a throwaway Rex session
luacheck lua init.lua recorder.lua tests
scripts/e2e      # everything CI runs against a disposable Rex server
```

`tests/smoke.sh` starts a private Rex server and creates a `test-rex-ledger` fixture session inside it. The test runs `tests/verify.lua` against its own temporary Ledger store, then removes the session and stops the server. `bash tests/hook.sh` runs the hook tests alone.

`tests/e2e_rex.sh` covers the actions and recorder in panes from `rex new`, `rex split` and `rex run`, set up as users have them, and runs `tests/unit.lua` in Rex's own Lua. Each script starts its own server and never touches yours.

Notes from past reviews are in [docs/history/](docs/history/).

# Releasing

Nobody edits a version number. When a merge to `main` contains a fix or a feature and CI passes on that commit, [version.yml](.github/workflows/version.yml) tags the next version and starts [release.yml](.github/workflows/release.yml), which publishes the GitHub release. `install.sh` picks up the new tag, so merge only what is ready to ship.

- A feature or a breaking change raises the minor number, and any other change that ships raises the patch. Merges with only docs, tests or CI commits release nothing. The commit subjects decide: see the [table](https://github.com/andrew-bierman/.github#versionyml).
- `M.version` in [lua/rex_ledger/init.lua](lua/rex_ledger/init.lua) reads `0.0.0` on branches, and the real number in the tag. A copy that reports `0.0.0` was installed from a branch.
- To choose the next number yourself, raise `start` in [version.json](.github/version.json) in a PR.
- Below 1.0, an Amber range such as `^0.2.0` picks up fixes in 0.2.x but not 0.3.0. After a minor release, raise the range in the README.
